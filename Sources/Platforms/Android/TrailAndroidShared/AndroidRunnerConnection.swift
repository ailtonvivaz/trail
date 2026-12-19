import Foundation
import Synchronization
import TrailRuntime

private struct AndroidRunnerRequestWaiter: Sendable {
    let id: UInt64
    let continuation: CheckedContinuation<Void, any Error>
}

private enum AndroidRunnerRequestGateError: Error, Sendable {
    case queueFull(maximumQueuedRequests: Int)
    case cancelledBeforeAdmission
    case invalidated

    var trailError: TrailError {
        switch self {
        case let .queueFull(maximumQueuedRequests):
            TrailError(
                code: .runnerUnavailable,
                message: "The Android Runner request queue is full.",
                retryable: true,
                details: [
                    .init(
                        key: "maximumQueuedRequests",
                        value: String(maximumQueuedRequests),
                    ),
                ],
            )
        case .cancelledBeforeAdmission:
            TrailError(
                code: .cancelled,
                message: "The Android Runner request was cancelled before dispatch.",
            )
        case .invalidated:
            TrailError(
                code: .runnerUnavailable,
                message: "The Android Runner generation was fenced before dispatch.",
            )
        }
    }
}

private actor AndroidRunnerExchangeDispatchState {
    /// The monotonic time the exchange reached the Runner, once it has.
    private(set) var startedAt: UInt64?
    private var abandonedBeforeDispatch = false
    /// The caller's deadline passed while the exchange was still queued.
    private(set) var withdrawnAtDeadline = false

    var started: Bool { startedAt != nil }

    /// Marks the exchange dispatched at `now`. Returns false, and dispatches nothing, when the
    /// caller already gave up on it while it was still queued.
    @discardableResult
    func markStarted(at now: UInt64) -> Bool {
        guard !abandonedBeforeDispatch else { return false }
        startedAt = now
        return true
    }

    /// At the caller's deadline: withdraws an exchange still queued (nil), or returns when the
    /// dispatched one reached the Runner, so its answer gets its own full window from there.
    func expireOrDispatchTime() -> UInt64? {
        guard let startedAt else {
            abandonedBeforeDispatch = true
            withdrawnAtDeadline = true
            return nil
        }
        return startedAt
    }

    /// Atomically gives up on a queued exchange: true when no byte was sent and none ever will
    /// be; false when the exchange already reached the Runner.
    func abandonIfNotStarted() -> Bool {
        guard !started else { return false }
        abandonedBeforeDispatch = true
        return true
    }
}

/// First-wins rendezvous between a running exchange, its caller's deadline and the caller's
/// cancellation. The exchange itself is never cancelled by the race: the caller decides what the
/// loser means (drain or poison) after the race resolves.
private final class AndroidRunnerExchangeRace<Value: Sendable>: Sendable {
    private enum State {
        case pending
        case waiting(CheckedContinuation<Value, any Error>)
        case finished(Result<Value, any Error>)
        case consumed
    }

    private let state = Mutex<State>(.pending)

    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Result<Value, any Error>? = state.withLock { current in
                switch current {
                case .pending:
                    current = .waiting(continuation)
                    return nil
                case let .finished(result):
                    current = .consumed
                    return result
                case .waiting, .consumed:
                    return .failure(CancellationError())
                }
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    func resolve(_ result: Result<Value, any Error>) {
        let waiter: CheckedContinuation<Value, any Error>? = state.withLock { current in
            switch current {
            case .pending:
                current = .finished(result)
                return nil
            case let .waiting(continuation):
                current = .consumed
                return continuation
            case .finished, .consumed:
                return nil
            }
        }
        waiter?.resume(with: result)
    }
}

/// Why the caller stopped waiting for an exchange before it finished.
private enum AndroidRunnerExchangeAbandonment: Error, Sendable {
    case deadline
    case cancelled
}

/// A Runner connection that can prove its own absence after the Runner process is gone.
package protocol AndroidRunnerRecoverableConnection: DeviceSessionConnection {
    func recoverAbsence() async -> SessionTeardownReport
}

/// Narrow internal capability exposed by the authenticated Runner connection once R6-D is
/// available. Screenshot deliberately does not belong here: its bytes come straight from the
/// host-side ADB capture path, while geometry and perception remain fenced to the warm Runner.
package protocol AndroidRunnerOutputConnection: AndroidRunnerRecoverableConnection {
    func screenGeometry() async throws -> ScreenGeometry
    func capturePerception(
        _ request: PerceptionRequest,
    ) async throws -> PlatformPerceptionObservation
}

/// Complete warm Runner capability surface published by the Android Session adapter.
///
/// Output and Input deliberately share the same authenticated transport and request gate. A
/// mutation must never escape through a parallel ADB command path or a second Runner channel.
package protocol AndroidRunnerSessionCapabilityConnection: AndroidRunnerOutputConnection, InputConnection {}

/// A Runner channel with unsolicited pushes (`AndroidRunnerPush`).
package protocol AndroidRunnerPushConnection: Sendable {
    /// A signal each time the Runner sends `push`; the first call subscribes this generation. The
    /// stream ends with the channel.
    func pushes(_ push: AndroidRunnerPush) async throws -> AsyncStream<Void>
}

/// Serializes complete protocol exchanges and bounds admission before any bytes are dispatched.
private actor AndroidRunnerRequestGate {
    private let maximumQueuedRequests: Int
    private var isHeld = false
    private var isInvalidated = false
    private var nextWaiterID: UInt64 = 0
    private var waiters: [AndroidRunnerRequestWaiter] = []
    private var cancelledBeforeInstall: Set<UInt64> = []

    init(maximumQueuedRequests: Int) {
        self.maximumQueuedRequests = maximumQueuedRequests
    }

    func withPermit<Value: Sendable>(
        _ operation: @Sendable () async throws -> Value,
    ) async throws -> Value {
        do {
            try await acquire()
        } catch is CancellationError {
            throw AndroidRunnerRequestGateError.cancelledBeforeAdmission
        }
        defer { release() }
        do {
            try Task.checkCancellation()
        } catch {
            throw AndroidRunnerRequestGateError.cancelledBeforeAdmission
        }
        return try await operation()
    }

    /// Atomically fences the gate while the uncertain mutation still owns its permit.
    /// Every queued operation fails pre-dispatch; `release()` cannot wake a successor.
    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        let pending = waiters
        waiters.removeAll()
        cancelledBeforeInstall.removeAll()
        for waiter in pending {
            waiter.continuation.resume(throwing: AndroidRunnerRequestGateError.invalidated)
        }
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        guard !isInvalidated else {
            throw AndroidRunnerRequestGateError.invalidated
        }
        guard isHeld else {
            isHeld = true
            return
        }
        guard waiters.count < maximumQueuedRequests else {
            throw AndroidRunnerRequestGateError.queueFull(
                maximumQueuedRequests: maximumQueuedRequests,
            )
        }

        nextWaiterID &+= 1
        let id = nextWaiterID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                install(
                    AndroidRunnerRequestWaiter(
                        id: id,
                        continuation: continuation,
                    ),
                )
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    private func install(_ waiter: AndroidRunnerRequestWaiter) {
        guard !isInvalidated else {
            waiter.continuation.resume(throwing: AndroidRunnerRequestGateError.invalidated)
            return
        }
        if cancelledBeforeInstall.remove(waiter.id) != nil || Task.isCancelled {
            waiter.continuation.resume(throwing: CancellationError())
            return
        }
        waiters.append(waiter)
    }

    private func cancel(id: UInt64) {
        guard !isInvalidated else { return }
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            cancelledBeforeInstall.insert(id)
            return
        }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        guard !isInvalidated else {
            isHeld = false
            return
        }
        guard !waiters.isEmpty else {
            isHeld = false
            return
        }
        waiters.removeFirst().continuation.resume()
    }
}

/// The device's wall clock may be set independently of the host recording the video.
/// Sample their relationship on each read, but keep the first projection of each mark
/// so a later timing update never moves its start or changes its duration.
struct AndroidRunnerJournalTimebase: Sendable {
    private static let capacity: UInt64 = 512
    private var starts: [UInt64: Int64] = [:]

    mutating func map(
        _ batch: AndroidRunnerJournalBatch, at hostTime: Date
    ) throws -> AndroidRunnerScreenReaderEvents {
        guard let hostMs = Int64(exactly: (hostTime.timeIntervalSince1970 * 1_000).rounded()),
              batch.elapsedRealtimeMs >= 0, batch.elapsedRealtimeMs <= hostMs,
              batch.entries.count <= Self.capacity
        else { throw AndroidRunnerPrivateProtocolError.malformedFrame }

        let oldestExcluded = batch.next > Self.capacity ? batch.next - Self.capacity : 0
        var previous = oldestExcluded
        var entries = batch.entries
        for index in entries.indices {
            let entry = entries[index]
            let playback = entry.startTimeMs ?? entry.timeMs
            let end = entry.endTimeMs ?? playback
            guard entry.mark > previous, entry.mark <= batch.next,
                  entry.timeMs >= 0, entry.timeMs <= playback, playback <= end, end <= batch.elapsedRealtimeMs
            else { throw AndroidRunnerPrivateProtocolError.malformedFrame }
            previous = entry.mark
            let start = starts[entry.mark] ?? (hostMs - (batch.elapsedRealtimeMs - entry.timeMs))
            entries[index].timeMs = start
            if let playback = entry.startTimeMs {
                let (mappedStart, overflow) = start.addingReportingOverflow(playback - entry.timeMs)
                guard !overflow else { throw AndroidRunnerPrivateProtocolError.malformedFrame }
                entries[index].startTimeMs = mappedStart
            }
            if let end = entry.endTimeMs {
                let (mappedEnd, overflow) = start.addingReportingOverflow(end - entry.timeMs)
                guard !overflow else { throw AndroidRunnerPrivateProtocolError.malformedFrame }
                entries[index].endTimeMs = mappedEnd
            }
        }
        for entry in entries { starts[entry.mark] = entry.timeMs }
        if starts.count > Self.capacity {
            starts = starts.filter { $0.key > oldestExcluded && $0.key <= batch.next }
        }
        return AndroidRunnerScreenReaderEvents(
            runnerInstanceID: batch.runnerInstanceID, entries: entries, next: batch.next, focus: batch.focus
        )
    }
}

/// Authenticated, persistent endpoint for exactly one Android Runner generation.
///
/// The connection owns graceful protocol shutdown plus the transport's socket/ADB-forward
/// teardown. Instrumentation process ownership remains with the Session adapter.
actor AndroidRunnerConnection: AndroidRunnerSessionCapabilityConnection,
    AndroidRunnerPushConnection,
    AndroidRunnerAccessibilityToolsConnection,
    AndroidRunnerClipboardToolsConnection,
    AndroidRunnerRegionalToolsConnection,
    AndroidRunnerScreenReaderConnection,
    AndroidRunnerFusedMockLocationConnection,
    AndroidRunnerMicrophoneConnection
{
    private let transport: AndroidRunnerTransport
    private let runnerInstanceID: String
    private let responseTimeoutNanoseconds: UInt64
    /// How long a read the caller abandoned may keep the channel while the Runner finishes it.
    private let lateResponseDrainNanoseconds: UInt64
    /// Every deadline this connection enforces (handshake, exchange, action, drain) is measured here.
    private let clock: any RuntimeClock
    private let gate: AndroidRunnerRequestGate
    private var journalTimebase = AndroidRunnerJournalTimebase()
    private var mutationOutcomeUncertain = false
    private var cachedClipboardToolsSupport: AndroidRunnerClipboardToolsSupport?
    private var cachedRegionalToolsSupport: Bool?
    /// The lists do not change while the device is up, so one read per connection serves every regional read.
    private var cachedRegionalSupported: AndroidRunnerRegionalSupported?
    private var shutdownTask: Task<SessionTeardownReport, Never>?
    private var subscribedPushes: Set<AndroidRunnerPush> = []

    /// A Runner that has not answered a read after this long is stuck, not slow: the channel is
    /// closed and the generation replaced. Reads observed during React Native screen transitions
    /// took up to ~8 s on a production React Native app; normal ones take well under one.
    static let defaultLateResponseDrainNanoseconds: UInt64 = 30_000_000_000

    private init(
        transport: AndroidRunnerTransport,
        runnerInstanceID: String,
        responseTimeoutNanoseconds: UInt64,
        lateResponseDrainNanoseconds: UInt64,
        clock: any RuntimeClock,
        maximumQueuedRequests: Int,
    ) {
        self.transport = transport
        self.runnerInstanceID = runnerInstanceID
        self.responseTimeoutNanoseconds = responseTimeoutNanoseconds
        self.lateResponseDrainNanoseconds = lateResponseDrainNanoseconds
        self.clock = clock
        gate = AndroidRunnerRequestGate(maximumQueuedRequests: maximumQueuedRequests)
    }

    /// Consumes the Runner-first handshake and proves readiness with an authenticated ping.
    static func open(
        transport: AndroidRunnerTransport,
        expectation: AndroidRunnerHandshakeExpectation,
        secret: Data,
        responseTimeoutNanoseconds: UInt64 = 5_000_000_000,
        lateResponseDrainNanoseconds: UInt64 = AndroidRunnerConnection.defaultLateResponseDrainNanoseconds,
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        maximumQueuedRequests: Int = 32,
    ) async throws -> AndroidRunnerConnection {
        do {
            guard responseTimeoutNanoseconds > 0 else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The Android Runner response timeout must be positive.",
                )
            }
            guard maximumQueuedRequests > 0 else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The Android Runner request queue limit must be positive.",
                )
            }
            let handshakeBody = try await withAndroidRunnerTimeout(
                nanoseconds: responseTimeoutNanoseconds,
                operation: "android-runner-handshake",
                clock: clock,
            ) {
                try await transport.receiveBody()
            }
            let handshake = try AndroidRunnerPrivateProtocol.validateHandshake(
                body: handshakeBody,
                expectation: expectation,
                secret: secret,
            )
            try await withAndroidRunnerTimeout(
                nanoseconds: responseTimeoutNanoseconds,
                operation: "android-runner-handshake-accepted",
                clock: clock,
            ) {
                try await transport.sendBody(
                    AndroidRunnerPrivateProtocol.acceptedBody(
                        handshake: handshake,
                        expectation: expectation,
                        secret: secret,
                    ),
                )
            }

            let connection = AndroidRunnerConnection(
                transport: transport,
                runnerInstanceID: handshake.runnerInstanceID,
                responseTimeoutNanoseconds: responseTimeoutNanoseconds,
                lateResponseDrainNanoseconds: lateResponseDrainNanoseconds,
                clock: clock,
                maximumQueuedRequests: maximumQueuedRequests,
            )
            // Authentication alone is not readiness. The same fenced instance must answer.
            try await connection.ping()
            return connection
        } catch {
            let report = await transport.close()
            throw SessionSetupFailure(
                error: mapError(error, operation: "android-runner-open"),
                resourceAbsenceProven: report.resourceAbsenceProven,
            )
        }
    }

    func ping() async throws {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        try await performExchange(operation: "android-runner-ping") { transport, requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.pingBody(requestID: requestID),
            )
            let response = try await transport.receiveBody()
            try AndroidRunnerPrivateProtocol.validatePong(
                body: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
        }
    }

    /// The Runner's `push`; the first call subscribes this generation. The stream ends with the
    /// channel. A Runner that does not know the subscribe (or has no source for it, such as a
    /// device without a hinge sensor) fails it: the caller keeps its safety read.
    func pushes(_ push: AndroidRunnerPush) async throws -> AsyncStream<Void> {
        try requireOpen()
        // Listening first: a push right after the subscription is not lost.
        let changes = await transport.pushes(push)
        if !subscribedPushes.contains(push) {
            let runnerInstanceID = runnerInstanceID
            try await performExchange(operation: "android-runner-\(push.rawValue)-subscribe") { transport, requestID in
                try await transport.sendBody(
                    AndroidRunnerPrivateProtocol.subscribeBody(push, requestID: requestID),
                )
                let response = try await transport.receiveBody()
                try AndroidRunnerPrivateProtocol.validateSubscribed(
                    push,
                    body: response,
                    requestID: requestID,
                    runnerInstanceID: runnerInstanceID,
                )
            }
            subscribedPushes.insert(push)
        }
        return changes
    }

    func screenGeometry() async throws -> ScreenGeometry {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-screen", drainsLateResponse: true) {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.screenBody(requestID: requestID),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.screenGeometry(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
        }
    }

    func capturePerception(
        _ request: PerceptionRequest,
    ) async throws -> PlatformPerceptionObservation {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-perception", drainsLateResponse: true) {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.perceptionBody(
                    requestID: requestID,
                    applicationID: request.applicationID,
                ),
            )
            let response = try await transport.receiveBody(
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
            )
            return try AndroidRunnerPrivateProtocol.perceptionObservation(
                from: response,
                request: request,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
        }
    }

    func captureAccessibilityTree(
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) async throws -> AndroidRunnerAccessibilitySnapshot {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-accessibility-tree", drainsLateResponse: true) {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.accessibilityTreeBody(
                    requestID: requestID,
                    maximumNodeCount: maximumNodeCount,
                    maximumDepth: maximumDepth,
                ),
            )
            let response = try await transport.receiveBody(
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
            )
            return try AndroidRunnerPrivateProtocol.accessibilityTreeSnapshot(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                maximumNodeCount: maximumNodeCount,
                maximumDepth: maximumDepth,
            )
        }
    }

    func hitTestAccessibility(
        at point: NormalizedPoint,
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) async throws -> AndroidRunnerAccessibilityHitTest {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-accessibility-hit-test", drainsLateResponse: true) {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.accessibilityHitTestBody(
                    requestID: requestID,
                    point: point,
                    maximumNodeCount: maximumNodeCount,
                    maximumDepth: maximumDepth,
                ),
            )
            let response = try await transport.receiveBody(
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
            )
            return try AndroidRunnerPrivateProtocol.accessibilityHitTestResult(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                maximumNodeCount: maximumNodeCount,
                maximumDepth: maximumDepth,
            )
        }
    }

    func supportsClipboardTools() async throws -> Bool {
        try await (clipboardToolsSupport()).read
    }

    func supportsClipboardWrite() async throws -> Bool {
        try await (clipboardToolsSupport()).write
    }

    func screenReaderEvents(since: UInt64?) async throws -> AndroidRunnerScreenReaderEvents {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-screen-reader-events", drainsLateResponse: true) {
            transport,
                requestID in
            let sent = Date()
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.screenReaderEventsBody(requestID: requestID, since: since),
            )
            let response = try await transport.receiveBody(
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
            )
            // The midpoint excludes time waiting for the request gate.
            let sample = sent.addingTimeInterval(Date().timeIntervalSince(sent) / 2)
            let batch = try AndroidRunnerPrivateProtocol.screenReaderEvents(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
            return try await self.mapJournal(batch, at: sample)
        }
    }

    private func mapJournal(
        _ batch: AndroidRunnerJournalBatch, at sample: Date
    ) throws -> AndroidRunnerScreenReaderEvents {
        try journalTimebase.map(batch, at: sample)
    }

    func focusScreenReader(at point: NormalizedPoint) async throws -> Bool {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-screen-reader-focus", drainsLateResponse: true) {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.screenReaderFocusBody(requestID: requestID, point: point),
            )
            let response = try await transport.receiveBody(
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
            )
            return try AndroidRunnerPrivateProtocol.screenReaderFocused(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
        }
    }

    func readClipboard() async throws -> String {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-clipboard-read", drainsLateResponse: true) {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.clipboardReadBody(requestID: requestID),
            )
            let response = try await transport.receiveBody(
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
            )
            return try AndroidRunnerPrivateProtocol.clipboardReadText(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
        }
    }

    /// One `readLocales()` per connection proves the Runner has the regional bridge.
    func supportsRegionalTools() async throws -> Bool {
        if let cachedRegionalToolsSupport {
            return cachedRegionalToolsSupport
        }
        let supported: Bool
        do {
            _ = try await readLocales()
            supported = true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.debugLog("android_runner_regional_probe_failed error=\(error)")
            supported = false
        }
        cachedRegionalToolsSupport = supported
        return supported
    }

    func readLocales() async throws -> [String] {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-regional-locales-read") {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.regionalLocalesReadBody(requestID: requestID),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.regionalLocales(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                expectedType: AndroidRunnerMessageType.regionalLocalesReadResult,
            )
        }
    }

    func readSupportedRegional() async throws -> AndroidRunnerRegionalSupported {
        if let cachedRegionalSupported {
            return cachedRegionalSupported
        }
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        let supported = try await performExchange(operation: "android-runner-regional-supported-read") {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.regionalSupportedReadBody(requestID: requestID),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.regionalSupported(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
        }
        cachedRegionalSupported = supported
        return supported
    }

    func writeLocales(_ languages: [String]) async throws -> [String] {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-regional-locales-write") {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.regionalLocalesWriteBody(
                    requestID: requestID,
                    languages: languages,
                ),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.regionalLocales(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                expectedType: AndroidRunnerMessageType.regionalLocalesWriteResult,
            )
        }
    }

    func setFusedMockLocation(latitude: Double, longitude: Double) async throws -> AndroidRunnerFusedMockResult {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-location-fused-mock-set") {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.locationFusedMockSetBody(
                    requestID: requestID,
                    latitude: latitude,
                    longitude: longitude,
                ),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.fusedMockResult(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                expectedType: AndroidRunnerMessageType.locationFusedMockSetResult,
            )
        }
    }

    func clearFusedMockLocation() async throws -> AndroidRunnerFusedMockResult {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-location-fused-mock-clear") {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.locationFusedMockClearBody(requestID: requestID),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.fusedMockResult(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                expectedType: AndroidRunnerMessageType.locationFusedMockClearResult,
            )
        }
    }

    func setMicrophone(packageName: String, audioBytes: Int, loop: Bool) async throws -> AndroidRunnerMicrophoneResult {
        try await setMicrophone(packageName: packageName, audioBytes: audioBytes, loop: loop, live: false)
    }

    func setLiveMicrophone(packageName: String) async throws -> AndroidRunnerMicrophoneResult {
        try await setMicrophone(packageName: packageName, audioBytes: 0, loop: false, live: true)
    }

    private func setMicrophone(
        packageName: String, audioBytes: Int, loop: Bool, live: Bool
    ) async throws -> AndroidRunnerMicrophoneResult {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-microphone-set") { transport, requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.microphoneSetBody(
                    requestID: requestID,
                    packageName: packageName,
                    audioBytes: audioBytes,
                    loop: loop,
                    live: live,
                ),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.microphoneResult(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                expectedType: AndroidRunnerMessageType.microphoneSetResult,
            )
        }
    }

    func streamMicrophoneAudio(_ chunk: Data) async throws -> Bool {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-microphone-stream") { transport, requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.microphoneStreamBody(requestID: requestID, chunk: chunk),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.microphoneAudioAccepted(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                expectedType: AndroidRunnerMessageType.microphoneStreamResult,
            )
        }
    }

    func appendMicrophoneAudio(offset: Int, chunk: Data) async throws -> Bool {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-microphone-audio") { transport, requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.microphoneAudioBody(requestID: requestID, offset: offset, chunk: chunk),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.microphoneAudioAccepted(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
        }
    }

    func clearMicrophone() async throws -> AndroidRunnerMicrophoneResult {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-microphone-clear") { transport, requestID in
            try await transport.sendBody(AndroidRunnerPrivateProtocol.microphoneClearBody(requestID: requestID))
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.microphoneResult(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                expectedType: AndroidRunnerMessageType.microphoneClearResult,
            )
        }
    }

    func microphoneState() async throws -> AndroidRunnerMicrophoneState {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        return try await performExchange(operation: "android-runner-microphone-state") { transport, requestID in
            try await transport.sendBody(AndroidRunnerPrivateProtocol.microphoneStateBody(requestID: requestID))
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.microphoneState(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
        }
    }

    @discardableResult
    func writeClipboard(_ text: String) async throws -> Int {
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        let expectedByteCount = text.utf8.count
        return try await performExchange(operation: "android-runner-clipboard-write") {
            transport,
                requestID in
            let body = try AndroidRunnerPrivateProtocol.clipboardWriteBody(
                requestID: requestID,
                text: text,
            )
            try await transport.sendBody(
                body,
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.clipboardWriteByteCount(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
                expectedByteCount: expectedByteCount,
            )
        }
    }

    private func clipboardToolsSupport() async throws -> AndroidRunnerClipboardToolsSupport {
        if let cachedClipboardToolsSupport {
            return cachedClipboardToolsSupport
        }
        try requireOpen()
        let runnerInstanceID = runnerInstanceID
        let support = try await performExchange(operation: "android-runner-clipboard-support", drainsLateResponse: true) {
            transport,
                requestID in
            try await transport.sendBody(
                AndroidRunnerPrivateProtocol.clipboardSupportBody(requestID: requestID),
            )
            let response = try await transport.receiveBody()
            return try AndroidRunnerPrivateProtocol.clipboardToolsSupport(
                from: response,
                requestID: requestID,
                runnerInstanceID: runnerInstanceID,
            )
        }
        cachedClipboardToolsSupport = support
        return support
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        try requireOpen()

        // Encoding is the final host-side validation boundary. In particular, an Android target
        // containing only a Runtime stable ID is rejected here, before admission and before any
        // byte can reach the Runner.
        let requestID = UUID().uuidString.lowercased()
        let body: Data
        do {
            body = try AndroidRunnerPrivateProtocol.actionBody(
                requestID: requestID,
                request: request,
            )
        } catch {
            throw Self.mapError(error, operation: "android-runner-action-encode")
        }

        let transport = transport
        let gate = gate
        let runnerInstanceID = runnerInstanceID
        let dispatchState = AndroidRunnerExchangeDispatchState()
        do {
            return try await Self.withDispatchDeadline(
                nanoseconds: Self.actionDeadline(
                    request.action,
                    base: responseTimeoutNanoseconds,
                ),
                operation: "android-runner-action",
                gate: gate,
                dispatchState: dispatchState,
                clock: clock,
            ) {
                // From this exact point forward the transport may have accepted mutation
                // bytes. No failure beyond this fence is retryable by this generation.
                do {
                    try await transport.sendBody(body)
                    let response = try await transport.receiveBody()
                    return try AndroidRunnerPrivateProtocol.actionResult(
                        from: response,
                        requestID: requestID,
                        runnerInstanceID: runnerInstanceID,
                        expectedRequest: request,
                    )
                } catch {
                    if let rejection = error as? TrailError,
                       Self.isKnownActionRejection(rejection)
                    {
                        throw rejection
                    }
                    // Fence before `withPermit` executes its defer/release. Otherwise a
                    // queued mutation could start in the gap before the outer catch closes
                    // the uncertain generation.
                    await gate.invalidate()
                    throw error
                }
            }
        } catch {
            if let trailError = error as? TrailError,
               Self.isKnownActionRejection(trailError)
            {
                // `actionResult` validates the response envelope, request, Runner instance,
                // action ID, scope and kind before surfacing this semantic allowlist.
                throw trailError
            }
            guard await dispatchState.started else {
                throw Self.mapError(error, operation: "android-runner-action")
            }

            // Fence this generation before suspension so actor reentrancy cannot admit another
            // operation while transport teardown is still proving absence.
            mutationOutcomeUncertain = true
            _ = await transport.close()
            throw Self.unknownActionError(actionID: request.actionID, cause: error)
        }
    }

    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        try requireOpen()
        // The Runner's pointer protocol carries one finger; several go below the guest (the
        // Emulator's gRPC, scrcpy). Never drop all but finger 0 silently.
        guard event.fingerCount == 1 else {
            throw TrailError(
                code: .inputUnsupported,
                message: "The Android Runner takes one finger per interactive pointer gesture.",
                details: [
                    .init(key: "capability", value: "interactivePointer.multiFinger"),
                    .init(key: "fingers", value: String(event.fingerCount)),
                ]
            )
        }

        let requestID = UUID().uuidString.lowercased()
        let body: Data
        do {
            body = try AndroidRunnerPrivateProtocol.interactivePointerBody(
                requestID: requestID,
                event: event,
            )
        } catch {
            throw Self.mapError(error, operation: "android-runner-pointer-encode")
        }

        let transport = transport
        let gate = gate
        let runnerInstanceID = runnerInstanceID
        let dispatchState = AndroidRunnerExchangeDispatchState()
        do {
            try await Self.withDispatchDeadline(
                nanoseconds: responseTimeoutNanoseconds,
                operation: "android-runner-pointer",
                gate: gate,
                dispatchState: dispatchState,
                clock: clock,
            ) {
                // Pointer phases are mutations as soon as the Runner can accept the frame.
                // A missing or malformed ACK fences the whole generation so a stale DOWN can
                // never overlap a later gesture on the same authenticated connection.
                do {
                    try await transport.sendBody(body)
                    let response = try await transport.receiveBody()
                    try AndroidRunnerPrivateProtocol.validateInteractivePointerResult(
                        from: response,
                        requestID: requestID,
                        runnerInstanceID: runnerInstanceID,
                        expectedEvent: event,
                    )
                } catch {
                    if let rejection = error as? TrailError,
                       Self.isKnownPointerRejection(rejection)
                    {
                        throw rejection
                    }
                    await gate.invalidate()
                    throw error
                }
            }
        } catch {
            if let trailError = error as? TrailError,
               Self.isKnownPointerRejection(trailError)
            {
                throw trailError
            }
            guard await dispatchState.started else {
                throw Self.mapError(error, operation: "android-runner-pointer")
            }

            mutationOutcomeUncertain = true
            _ = await transport.close()
            throw Self.unknownPointerError(event: event, cause: error)
        }
    }

    func shutdown() async -> SessionTeardownReport {
        if let shutdownTask {
            return await shutdownTask.value
        }

        let transport = transport
        let gate = gate
        let runnerInstanceID = runnerInstanceID
        let timeout = responseTimeoutNanoseconds
        let clock = clock
        let canRequestGracefulShutdown = !mutationOutcomeUncertain
        let task = Task<SessionTeardownReport, Never> {
            var failures: [CleanupFailure] = []
            if canRequestGracefulShutdown {
                do {
                    try await withAndroidRunnerTimeout(
                        nanoseconds: timeout,
                        operation: "android-runner-graceful-shutdown",
                        clock: clock,
                    ) {
                        try await gate.withPermit {
                            let requestID = UUID().uuidString.lowercased()
                            try await transport.sendBody(
                                AndroidRunnerPrivateProtocol.shutdownBody(requestID: requestID),
                            )
                            let response = try await transport.receiveBody()
                            try AndroidRunnerPrivateProtocol.validateClosing(
                                body: response,
                                requestID: requestID,
                                runnerInstanceID: runnerInstanceID,
                            )
                        }
                    }
                } catch {
                    if Self.runnerAlreadyGone(error) {
                        // Nobody is left to ask: the transport close below frees the host side and
                        // proves it, which is what a device stop needs.
                        AndroidLog.runner.debug(
                            "Android Runner already gone before its graceful shutdown",
                            ["error": .error(error)]
                        )
                    } else {
                        let mapped = Self.mapError(
                            error,
                            operation: "android-runner-graceful-shutdown",
                        )
                        failures.append(
                            CleanupFailure(
                                resource: "android-runner-private-channel",
                                code: mapped.code,
                                message: mapped.message,
                            ),
                        )
                    }
                }
            }

            let transportReport = await transport.close()
            return SessionTeardownReport(
                resourceAbsenceProven: transportReport.resourceAbsenceProven,
                failures: failures + transportReport.failures,
            )
        }
        shutdownTask = task
        return await task.value
    }

    /// The Runner cannot be asked to shut down because its channel is already closed or fenced
    /// (the process was killed, or an earlier exchange lost the channel). A slow or refusing
    /// Runner is not this case: it still reports its failure.
    private static func runnerAlreadyGone(_ error: any Error) -> Bool {
        if let transport = error as? AndroidRunnerTransportError {
            return transport == .connectionClosed || transport == .connectionFailed
        }
        if let gate = error as? AndroidRunnerRequestGateError {
            if case .invalidated = gate { return true }
        }
        return false
    }

    func recoverAbsence() async -> SessionTeardownReport {
        await transport.recoverAbsence()
    }

    /// Runs one complete request/response exchange under the gate.
    ///
    /// The caller waits at most `responseTimeoutNanoseconds` for an exchange still queued, and an
    /// exchange dispatched near the end of that wait gets `responseTimeoutNanoseconds` from its
    /// dispatch, so the longest wait is the time spent queued plus one response window. What happens
    /// to an exchange the caller stops waiting for depends on how far it got:
    /// - still queued behind another exchange: it is withdrawn before any byte is sent, and the
    ///   caller gets a timeout marked `abandonedRunnerRead` (nothing was torn down);
    /// - dispatched and `drainsLateResponse` (reads): the Runner is answering, just slowly (an
    ///   app in a screen transition answers every accessibility call slowly). The exchange keeps
    ///   the gate, reads the late answer, discards it, and only then admits the next request, so
    ///   the channel stays aligned and the Runner stays up. The caller gets the same marked
    ///   timeout. Only an answer that never comes within `lateResponseDrainNanoseconds` poisons
    ///   the channel;
    /// - dispatched otherwise: the channel is closed, as a request whose answer is lost leaves it
    ///   misaligned.
    private func performExchange<Value: Sendable>(
        operation: String,
        drainsLateResponse: Bool = false,
        body: @escaping @Sendable (AndroidRunnerTransport, String) async throws -> Value,
    ) async throws -> Value {
        let transport = transport
        let gate = gate
        let clock = clock
        let dispatchState = AndroidRunnerExchangeDispatchState()
        let exchangeBound = drainsLateResponse
            ? max(lateResponseDrainNanoseconds, responseTimeoutNanoseconds)
            : responseTimeoutNanoseconds
        // The Runner serves one request at a time, so an exchange can wait behind another before it is
        // dispatched. Its response deadline runs from the dispatch: time spent queued is not the Runner
        // failing to answer, and cutting an answer that is still on time would close a healthy channel.
        let exchange = Task<Value, any Error> {
            do {
                return try await gate.withPermit {
                    guard await dispatchState.markStarted(at: clock.now()) else {
                        throw AndroidRunnerRequestGateError.cancelledBeforeAdmission
                    }
                    return try await withAndroidRunnerTimeout(
                        nanoseconds: exchangeBound,
                        operation: operation,
                        clock: clock,
                    ) {
                        try await body(transport, UUID().uuidString.lowercased())
                    }
                }
            } catch {
                let mapped = Self.mapError(error, operation: operation)
                if await dispatchState.started, Self.poisonsTransport(mapped.code) {
                    _ = await transport.close()
                }
                throw mapped
            }
        }

        let race = AndroidRunnerExchangeRace<Value>()
        Task {
            race.resolve(await exchange.result)
        }
        let responseTimeoutNanoseconds = responseTimeoutNanoseconds
        let timerDeadline = androidRunnerDeadline(after: responseTimeoutNanoseconds, on: clock)
        let timer = Task {
            do {
                try await clock.sleep(untilMonotonicNanoseconds: timerDeadline)
                if let startedAt = await dispatchState.expireOrDispatchTime() {
                    let responseDeadline = monotonicDeadline(
                        after: .nanoseconds(Int64(clamping: responseTimeoutNanoseconds)),
                        from: startedAt,
                    )
                    if responseDeadline > timerDeadline {
                        try await clock.sleep(untilMonotonicNanoseconds: responseDeadline)
                    }
                }
            } catch is CancellationError {
                // The exchange finished first and cancelled this timer: nothing to report.
                return
            } catch {
                Self.debugLog("android_runner_exchange_timer_sleep_failed operation=\(operation) error=\(error)")
            }
            race.resolve(.failure(AndroidRunnerExchangeAbandonment.deadline))
        }
        let outcome: Result<Value, any Error>
        do {
            let value = try await withTaskCancellationHandler {
                try await race.wait()
            } onCancel: {
                race.resolve(.failure(AndroidRunnerExchangeAbandonment.cancelled))
            }
            outcome = .success(value)
        } catch {
            outcome = .failure(error)
        }
        timer.cancel()

        switch outcome {
        case let .success(value):
            return value
        case let .failure(error):
            guard let abandonment = error as? AndroidRunnerExchangeAbandonment else {
                throw error
            }
            if await dispatchState.abandonIfNotStarted() {
                // Nothing reached the Runner; let the queued exchange go.
                exchange.cancel()
                Self.debugLog(
                    "android_runner_exchange_withdrawn operation=\(operation) reason=\(abandonment)",
                )
                throw Self.abandonmentError(abandonment, operation: operation)
            }
            if drainsLateResponse {
                // The Runner is still answering; the exchange keeps the gate until it does.
                Self.debugLog(
                    "android_runner_read_abandoned operation=\(operation) reason=\(abandonment) "
                        + "drainBoundMs=\(exchangeBound / 1_000_000)",
                )
                throw Self.abandonmentError(abandonment, operation: operation)
            }
            // A dispatched request whose answer the caller will not read misaligns the channel.
            exchange.cancel()
            _ = await exchange.result
            switch abandonment {
            case .cancelled:
                throw Self.mapError(CancellationError(), operation: operation)
            case .deadline:
                throw Self.deadlineError(operation: operation)
            }
        }
    }

    /// Runs a mutation once the gate admits it. Waiting in the queue is bounded by `nanoseconds` from
    /// the call: a mutation still queued then is withdrawn and never dispatched. Once dispatched, its
    /// answer gets the whole `nanoseconds` from the dispatch, so time spent behind another request
    /// never cuts an answer that is still on time.
    private static func withDispatchDeadline<Value: Sendable>(
        nanoseconds: UInt64,
        operation: String,
        gate: AndroidRunnerRequestGate,
        dispatchState: AndroidRunnerExchangeDispatchState,
        clock: any RuntimeClock,
        dispatch: @escaping @Sendable () async throws -> Value,
    ) async throws -> Value {
        let queueDeadline = androidRunnerDeadline(after: nanoseconds, on: clock)
        let exchange = Task<Value, any Error> {
            try await gate.withPermit {
                guard await dispatchState.markStarted(at: clock.now()) else {
                    throw AndroidRunnerRequestGateError.cancelledBeforeAdmission
                }
                return try await withAndroidRunnerTimeout(
                    nanoseconds: nanoseconds,
                    operation: operation,
                    clock: clock,
                    body: dispatch,
                )
            }
        }
        let withdrawal = Task {
            do {
                try await clock.sleep(untilMonotonicNanoseconds: queueDeadline)
            } catch is CancellationError {
                // The mutation finished first and cancelled this timer: nothing to withdraw.
                return
            } catch {
                debugLog("android_runner_dispatch_timer_sleep_failed operation=\(operation) error=\(error)")
            }
            if await dispatchState.expireOrDispatchTime() == nil {
                exchange.cancel()
            }
        }
        defer { withdrawal.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await exchange.value
            } onCancel: {
                exchange.cancel()
            }
        } catch {
            guard await dispatchState.withdrawnAtDeadline else { throw error }
            throw TrailError(
                code: .timeout,
                message: "The Android Runner operation exceeded its deadline.",
                retryable: true,
                details: [.init(key: "operation", value: operation)],
            )
        }
    }

    private static func abandonmentError(
        _ abandonment: AndroidRunnerExchangeAbandonment,
        operation: String,
    ) -> any Error {
        switch abandonment {
        case .cancelled:
            CancellationError()
        case .deadline:
            deadlineError(operation: operation).abandonedRunnerRead()
        }
    }

    private static func deadlineError(operation: String) -> TrailError {
        TrailError(
            code: .timeout,
            message: "The Android Runner operation exceeded its deadline.",
            retryable: true,
            details: [.init(key: "operation", value: operation)],
        )
    }

    private static func debugLog(_ message: String) {
        AndroidLog.runner.debug("\(message, privacy: .private)")
    }

    private func requireOpen() throws {
        guard shutdownTask == nil, !mutationOutcomeUncertain else {
            throw TrailError(
                code: .runnerUnavailable,
                message: "The Android Runner session is unavailable or shutting down.",
            )
        }
    }

    private static func mapError(_ error: any Error, operation: String) -> TrailError {
        if let setupFailure = error as? SessionSetupFailure {
            return setupFailure.error
        }
        if let trailError = error as? TrailError {
            return trailError
        }
        if let protocolError = error as? AndroidRunnerPrivateProtocolError {
            return protocolError.trailError
        }
        if let transportError = error as? AndroidRunnerTransportError {
            return transportError.trailError
        }
        if let gateError = error as? AndroidRunnerRequestGateError {
            return gateError.trailError
        }
        if error is CancellationError {
            return TrailError(
                code: .cancelled,
                message: "The Android Runner operation was cancelled.",
                details: [.init(key: "operation", value: operation)],
            )
        }
        return TrailError(
            code: .runnerUnavailable,
            message: "The Android Runner operation failed.",
            retryable: true,
            details: [.init(key: "operation", value: operation)],
            causes: [.internal],
        )
    }

    private static func poisonsTransport(_ code: TrailErrorCode) -> Bool {
        switch code {
        case .cancelled, .timeout, .protocolMismatch, .runnerIncompatible,
             .runnerUnavailable, .unauthenticated:
            true
        default:
            false
        }
    }

    private static func isKnownActionRejection(_ error: TrailError) -> Bool {
        guard error.details.contains(
            .init(key: "origin", value: "authenticated-android-runner"),
        ) else {
            return false
        }
        return switch error.code {
        case .invalidArgument, .applicationNotForeground, .applicationContextChanged,
             .capabilityUnavailable,
             .targetNotFound, .targetAmbiguous, .targetNotActionable, .inputUnsupported,
             // Decided while resolving the element, before any dispatch.
             .systemOverlayPresent,
             .timeout:
            true
        default:
            false
        }
    }

    private static func isKnownPointerRejection(_ error: TrailError) -> Bool {
        guard error.details.contains(
            .init(key: "origin", value: "authenticated-android-runner"),
        ) else {
            return false
        }
        // These failures are established before the Runner can inject a pointer phase. State or
        // sequence failures are intentionally not allowlisted because they imply host/guest
        // divergence and require generation fencing to release any possibly active touch.
        return switch error.code {
        case .capabilityUnavailable, .inputUnsupported:
            true
        default:
            false
        }
    }

    private static func actionDeadline(
        _ action: PlatformInputAction,
        base: UInt64,
    ) -> UInt64 {
        let allowedMilliseconds: UInt64 = switch action {
        case let .physical(physical):
            switch physical {
            case .tap, .pressKey, .home, .back, .appSwitcher, .shake:
                2000
            case .doubleTap:
                3000
            case let .longPress(_, duration), let .swipe(_, _, duration):
                duration.milliseconds + 2000
            case let .drag(_, _, hold, move):
                hold.milliseconds + move.milliseconds + 2000
            case let .pressButton(_, hold):
                hold.milliseconds + 2000
            case let .multiTouch(gesture):
                (gesture.duration?.milliseconds ?? MultiTouchGesture.tapHoldMilliseconds) + 2000
            case let .typeFocused(text):
                textDeadlineMilliseconds(text)
            }
        case let .element(element):
            switch element {
            case .tap:
                2000
            case .doubleTap:
                3000
            case let .longPress(_, _, duration):
                duration.milliseconds + 2000
            case let .type(_, _, text):
                textDeadlineMilliseconds(text) + focusHandoffDeadlineMilliseconds
            case let .fill(_, _, text):
                // The clear runs before the text; its length is only known on the device.
                textDeadlineMilliseconds(text) + focusHandoffDeadlineMilliseconds
                    + fillClearDeadlineMilliseconds
            }
        }
        let converted = allowedMilliseconds.multipliedReportingOverflow(by: 1_000_000)
        let actionNanoseconds = converted.overflow ? UInt64.max : converted.partialValue
        let sum = base.addingReportingOverflow(actionNanoseconds)
        return sum.overflow ? UInt64.max : sum.partialValue
    }

    /// The Runner waits up to this long for a tapped field to take focus before typing
    /// (`FOCUS_HANDOFF_TIMEOUT_MILLISECONDS`); a slow host must not run out the action's deadline.
    private static let focusHandoffDeadlineMilliseconds: UInt64 = 5000

    /// Budget for a fill's clear: select-all and one delete, or the key fallback for a long value.
    private static let fillClearDeadlineMilliseconds: UInt64 = 10000

    private static func textDeadlineMilliseconds(_ text: String) -> UInt64 {
        let scalarCount = UInt64(text.unicodeScalars.count)
        let typing = scalarCount.multipliedReportingOverflow(by: 250)
        guard !typing.overflow else { return UInt64.max }
        let total = typing.partialValue.addingReportingOverflow(5000)
        return total.overflow ? UInt64.max : total.partialValue
    }

    private static func unknownActionError(
        actionID: String,
        cause: any Error,
    ) -> TrailError {
        TrailError(
            code: .actionOutcomeUnknown,
            message: "The Android Runner action may have executed, but its authenticated acknowledgement was not received.",
            details: [
                .init(key: "actionId", value: actionID),
                .init(key: "cause", value: safeActionCause(cause)),
            ],
        )
    }

    private static func unknownPointerError(
        event: InteractivePointerEvent,
        cause: any Error,
    ) -> TrailError {
        TrailError(
            code: .actionOutcomeUnknown,
            message: "The Android Runner pointer phase may have executed, but its authenticated acknowledgement was not received.",
            details: [
                .init(key: "gestureId", value: event.gestureID),
                .init(key: "sequence", value: String(event.sequence)),
                .init(key: "phase", value: event.phase.rawValue),
                .init(key: "cause", value: safeActionCause(cause)),
            ],
        )
    }

    private static func safeActionCause(_ error: any Error) -> String {
        if let trailError = error as? TrailError {
            return trailError.code.rawValue
        }
        if let protocolError = error as? AndroidRunnerPrivateProtocolError {
            return protocolError.trailError.code.rawValue
        }
        if let transportError = error as? AndroidRunnerTransportError {
            return transportError.trailError.code.rawValue
        }
        if let gateError = error as? AndroidRunnerRequestGateError {
            return gateError.trailError.code.rawValue
        }
        if error is CancellationError {
            return TrailErrorCode.cancelled.rawValue
        }
        return TrailErrorCode.internal.rawValue
    }
}
