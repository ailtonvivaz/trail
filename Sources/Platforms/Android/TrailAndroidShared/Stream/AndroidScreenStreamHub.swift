import Foundation
import Synchronization
import TrailRuntime

package protocol AndroidScreenStreamHubbing: Sendable {
    func openScreenStream(
        geometry: ScreenGeometry
    ) throws -> any PlatformScreenStreamSubscription
    func openScreenStream(
        geometry: ScreenGeometry,
        maximumChunks: Int,
        maximumBytes: Int
    ) throws -> any PlatformScreenStreamSubscription
    func openVisualObservation(
        geometry: ScreenGeometry
    ) throws -> any PlatformVisualObservationSubscription
    func shutdown() async -> SessionTeardownReport
    /// `guestSerial` is the adb serial the guest commands ride when the generation's own route is
    /// gone but the same boot is reachable over another one.
    func recoverAbsence(guestSerial: String?) async -> SessionTeardownReport
    /// The producer's control channel, starting the producer when no subscriber started it yet;
    /// `declaredGeometry` is read only then.
    func controlTarget(
        declaredGeometry: @Sendable () async throws -> ScreenGeometry
    ) async throws -> AndroidStreamControlTarget
}

extension AndroidScreenStreamHubbing {
    package func openScreenStream(
        geometry: ScreenGeometry,
        maximumChunks _: Int,
        maximumBytes _: Int
    ) throws -> any PlatformScreenStreamSubscription {
        try openScreenStream(geometry: geometry)
    }

    package func controlTarget(
        declaredGeometry _: @Sendable () async throws -> ScreenGeometry
    ) async throws -> AndroidStreamControlTarget {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "This Android screen stream has no control channel.",
            details: [.init(key: "capability", value: "streamControl")]
        )
    }
}

/// Owns one warm Android producer and isolates each consumer behind a bounded mailbox.
package final class AndroidScreenStreamHub: AndroidScreenStreamHubbing, Sendable {
    private typealias VisualWaiter = VisualSampleWait

    private struct VisualOwner {
        var minimumSequence: UInt64
        var waiter: VisualWaiter?
    }

    private struct RecoveryFlight {
        let identifier: UUID
        let task: Task<SessionTeardownReport, Never>
    }

    private struct CachedDecoderConfiguration: Sendable {
        let epoch: ScreenStreamEpoch
        let format: ScreenStreamFormat
        let geometry: ScreenGeometry
        let payload: Data
    }

    private enum EncodedPacketAdmission {
        case configuration(
            mailboxes: [AndroidBoundedScreenStreamMailbox]
        )
        case synchronizationPoint(
            epoch: ScreenStreamEpoch,
            configuration: CachedDecoderConfiguration,
            configurationSequence: UInt64,
            keyframeSequence: UInt64,
            mailboxes: [AndroidBoundedScreenStreamMailbox]
        )
        case delta(
            epoch: ScreenStreamEpoch,
            sequence: UInt64,
            mailboxes: [AndroidBoundedScreenStreamMailbox],
            geometryChanged: Bool
        )
        case failure(TrailError)
    }

    private struct State {
        var stopped = false
        var terminalError: TrailError?
        var sourceStarted = false
        var declaredGeometry: ScreenGeometry?
        var currentGeometry: ScreenGeometry?
        var epochRawValue: UInt64 = 0
        var encodedSequence: UInt64 = 0
        var visualSequence: UInt64 = 0
        var latestConfiguration: CachedDecoderConfiguration?
        var latestVisualSample: PlatformVisualSample?
        var keyframeRequestOutstanding = false
        var videoMailboxes: [UUID: AndroidBoundedScreenStreamMailbox] = [:]
        var visualOwners: [UUID: VisualOwner] = [:]
        var shutdownTask: Task<SessionTeardownReport, Never>?
        var recoveryFlight: RecoveryFlight?
        var provenRecoveryReport: SessionTeardownReport?
    }

    private let source: any AndroidScreenStreamSourcing
    private let clock: any RuntimeClock
    private let state = Mutex(State())

    package init(
        source: any AndroidScreenStreamSourcing,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.source = source
        self.clock = clock
    }

    package func openScreenStream(
        geometry: ScreenGeometry
    ) throws -> any PlatformScreenStreamSubscription {
        try openScreenStream(
            geometry: geometry,
            maximumChunks: ScreenStreamLimits.maximumMailboxChunks,
            maximumBytes: ScreenStreamLimits.maximumMailboxBytes
        )
    }

    package func openScreenStream(
        geometry: ScreenGeometry,
        maximumChunks: Int,
        maximumBytes: Int
    ) throws -> any PlatformScreenStreamSubscription {
        let identifier = UUID()
        let mailbox: AndroidBoundedScreenStreamMailbox = try state.withLock { state in
            try Self.requireOpen(state)
            state.declaredGeometry = geometry
            let mailbox = AndroidBoundedScreenStreamMailbox(
                maximumChunks: maximumChunks,
                maximumBytes: maximumBytes,
                onKeyframeRequest: { [weak self] in self?.requestKeyframe() }
            )
            state.videoMailboxes[identifier] = mailbox
            return mailbox
        }

        do {
            try ensureSourceStarted()
        } catch {
            removeVideoSubscriber(identifier)
            throw error
        }
        mailbox.requestKeyframe()
        return AndroidHubScreenStreamSubscription(
            mailbox: mailbox,
            onCancel: { [weak self] in self?.removeVideoSubscriber(identifier) }
        )
    }

    package func openVisualObservation(
        geometry: ScreenGeometry
    ) throws -> any PlatformVisualObservationSubscription {
        let identifier = UUID()
        try state.withLock { state in
            try Self.requireOpen(state)
            state.declaredGeometry = geometry
            state.visualOwners[identifier] = VisualOwner(
                minimumSequence: state.visualSequence &+ 1
            )
        }

        do {
            try ensureSourceStarted()
        } catch {
            removeVisualSubscriber(identifier)
            throw error
        }
        source.requestVisualSample()
        return AndroidHubVisualObservationSubscription(
            latest: { [weak self] in
                guard let self else {
                    throw TrailError(code: .cancelled, message: "Android visual observation is closed.")
                }
                return try await self.latestVisualSample(for: identifier)
            },
            onCancel: { [weak self] in self?.removeVisualSubscriber(identifier) }
        )
    }

    package func controlTarget(
        declaredGeometry: @Sendable () async throws -> ScreenGeometry
    ) async throws -> AndroidStreamControlTarget {
        let needsGeometry = try state.withLock { state in
            try Self.requireOpen(state)
            return state.declaredGeometry == nil
        }
        if needsGeometry {
            let geometry = try await declaredGeometry()
            try state.withLock { state in
                try Self.requireOpen(state)
                if state.declaredGeometry == nil { state.declaredGeometry = geometry }
            }
        }
        try ensureSourceStarted()
        return try await source.controlTarget()
    }

    package func shutdown() async -> SessionTeardownReport {
        await beginShutdown(throwing: nil).value
    }

    package func recoverAbsence(guestSerial: String?) async -> SessionTeardownReport {
        let initial = await beginShutdown(throwing: nil).value
        if initial.resourceAbsenceProven { return initial }

        let flight = state.withLock { state -> RecoveryFlight in
            if let proven = state.provenRecoveryReport {
                return RecoveryFlight(
                    identifier: UUID(),
                    task: Task { proven }
                )
            }
            if let recoveryFlight = state.recoveryFlight { return recoveryFlight }
            let identifier = UUID()
            let source = self.source
            let created = RecoveryFlight(
                identifier: identifier,
                task: Task { await source.recoverAbsence(guestSerial: guestSerial) }
            )
            state.recoveryFlight = created
            return created
        }

        let report = await flight.task.value
        state.withLock { state in
            guard state.recoveryFlight?.identifier == flight.identifier else { return }
            state.recoveryFlight = nil
            if report.resourceAbsenceProven {
                state.provenRecoveryReport = report
            }
        }
        return report
    }

    private func ensureSourceStarted() throws {
        let startGeometry = try state.withLock { state -> ScreenGeometry? in
            try Self.requireOpen(state)
            guard !state.sourceStarted else { return nil }
            guard let declaredGeometry = state.declaredGeometry else {
                throw TrailError(
                    code: .internal,
                    message: "Android screen stream source start requires declared Runner geometry."
                )
            }
            // Admission is reserved before start so a reentrant source callback cannot start twice.
            state.sourceStarted = true
            return declaredGeometry
        }
        guard let startGeometry else { return }

        do {
            try source.start(
                declaredGeometry: startGeometry,
                onEvent: { [weak self] event in self?.receive(event) },
                onTerminal: { [weak self] error in self?.beginShutdown(throwing: error) }
            )
            try state.withLock { try Self.requireOpen($0) }
        } catch {
            let terminal = Self.trailError(
                error,
                message: "The Android screen stream producer could not be started."
            )
            beginShutdown(throwing: terminal)
            throw terminal
        }
    }

    private func receive(_ event: AndroidScreenStreamSourceEvent) {
        switch event {
        case let .packet(packet):
            receive(packet)
        case let .visual(frame):
            receive(frame)
        case let .statistics(producer):
            receive(producer)
        }
    }

    private func receive(_ packet: AndroidScreenStreamPacket) {
        let traced = packet.kind != .delta
        if traced { Self.debugLog("hub receive \(packet.kind) begin") }
        defer { if traced { Self.debugLog("hub receive \(packet.kind) end") } }
        let admission = state.withLock {
            state -> EncodedPacketAdmission? in
            guard !state.stopped else { return nil }
            let geometryChanged = Self.acceptGeometry(packet.geometry, state: &state)
            guard let epoch = try? ScreenStreamEpoch(rawValue: state.epochRawValue) else {
                return .failure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android screen stream exhausted its decoder epoch space."
                ))
            }
            let mailboxes = Array(state.videoMailboxes.values)

            switch packet.kind {
            case .configuration:
                guard !packet.payload.isEmpty,
                      packet.payload.count <= ScreenStreamLimits.maximumPayloadBytes
                else {
                    return .failure(TrailError(
                        code: .hostTransportUnavailable,
                        message: "The Android screen stream producer emitted invalid H.264 configuration."
                    ))
                }
                state.latestConfiguration = CachedDecoderConfiguration(
                    epoch: epoch,
                    format: packet.format,
                    geometry: packet.geometry,
                    payload: packet.payload
                )
                return .configuration(mailboxes: mailboxes)

            case .keyframe:
                state.keyframeRequestOutstanding = false
                guard let configuration = state.latestConfiguration,
                      configuration.epoch == epoch,
                      configuration.format == packet.format,
                      configuration.geometry == packet.geometry
                else {
                    return .failure(TrailError(
                        code: .hostTransportUnavailable,
                        message: "An Android H.264 keyframe arrived without compatible decoder configuration for its epoch."
                    ))
                }
                guard state.encodedSequence <= UInt64.max - 2 else {
                    return .failure(Self.encodedSequenceExhaustedError())
                }
                let configurationSequence = state.encodedSequence + 1
                let keyframeSequence = configurationSequence + 1
                state.encodedSequence = keyframeSequence
                return .synchronizationPoint(
                    epoch: epoch,
                    configuration: configuration,
                    configurationSequence: configurationSequence,
                    keyframeSequence: keyframeSequence,
                    mailboxes: mailboxes
                )

            case .delta:
                guard state.encodedSequence < UInt64.max else {
                    return .failure(Self.encodedSequenceExhaustedError())
                }
                state.encodedSequence += 1
                return .delta(
                    epoch: epoch,
                    sequence: state.encodedSequence,
                    mailboxes: mailboxes,
                    geometryChanged: geometryChanged
                )
            }
        }
        guard let admission else { return }

        switch admission {
        case let .configuration(mailboxes):
            for mailbox in mailboxes { mailbox.awaitNextSynchronizationPoint() }

        case let .synchronizationPoint(
            epoch,
            cachedConfiguration,
            configurationSequence,
            keyframeSequence,
            mailboxes
        ):
            do {
                let configuration = try EncodedScreenChunk(
                    kind: .configuration,
                    codec: .h264,
                    format: cachedConfiguration.format,
                    epoch: epoch,
                    sequence: configurationSequence,
                    capturedAtMonotonicNanoseconds: packet.capturedAtMonotonicNanoseconds,
                    geometry: packet.geometry,
                    payload: cachedConfiguration.payload
                )
                let keyframe = try EncodedScreenChunk(
                    kind: .keyframe,
                    codec: .h264,
                    format: packet.format,
                    epoch: epoch,
                    sequence: keyframeSequence,
                    capturedAtMonotonicNanoseconds: packet.capturedAtMonotonicNanoseconds,
                    geometry: packet.geometry,
                    payload: packet.payload
                )
                for mailbox in mailboxes {
                    mailbox.offerSynchronizationPoint(
                        configuration: configuration,
                        keyframe: keyframe
                    )
                }
            } catch {
                beginShutdown(throwing: Self.trailError(
                    error,
                    message: "The Android screen stream producer emitted an invalid H.264 synchronization point."
                ))
            }

        case let .delta(epoch, sequence, mailboxes, geometryChanged):
            if geometryChanged {
                for mailbox in mailboxes { mailbox.awaitNextSynchronizationPoint() }
                requestKeyframe()
            }
            do {
                let chunk = try EncodedScreenChunk(
                    kind: .delta,
                    codec: .h264,
                    format: packet.format,
                    epoch: epoch,
                    sequence: sequence,
                    capturedAtMonotonicNanoseconds: packet.capturedAtMonotonicNanoseconds,
                    geometry: packet.geometry,
                    payload: packet.payload
                )
                for mailbox in mailboxes { mailbox.offer(.chunk(chunk)) }
            } catch {
                beginShutdown(throwing: Self.trailError(
                    error,
                    message: "The Android screen stream producer emitted an invalid H.264 delta."
                ))
            }

        case let .failure(error):
            beginShutdown(throwing: error)
        }
    }

    private static func debugLog(_ message: String) {
        AndroidLog.stream.debug("\(message, privacy: .private)")
    }

    private func receive(_ frame: AndroidScreenStreamVisualFrame) {
        let admission = state.withLock {
            state -> (ScreenStreamEpoch, UInt64, [AndroidBoundedScreenStreamMailbox], Bool)? in
            guard !state.stopped else { return nil }
            let geometryChanged = Self.acceptGeometry(frame.geometry, state: &state)
            state.visualSequence &+= 1
            guard state.visualSequence > 0,
                  let epoch = try? ScreenStreamEpoch(rawValue: state.epochRawValue)
            else { return nil }
            return (epoch, state.visualSequence, Array(state.videoMailboxes.values), geometryChanged)
        }
        guard let admission else { return }

        if admission.3 {
            for mailbox in admission.2 { mailbox.awaitNextSynchronizationPoint() }
            requestKeyframe()
        }

        let sample: PlatformVisualSample
        do {
            sample = try PlatformVisualSample(
                epoch: admission.0,
                sequence: admission.1,
                capturedAtMonotonicNanoseconds: frame.capturedAtMonotonicNanoseconds,
                geometry: frame.geometry,
                luma: frame.luma
            )
        } catch {
            beginShutdown(throwing: Self.trailError(
                error,
                message: "The Android screen stream producer emitted an invalid visual sample."
            ))
            return
        }

        let waiters = state.withLock { state -> [VisualWaiter] in
            guard !state.stopped else { return [] }
            state.latestVisualSample = sample
            var waiters: [VisualWaiter] = []
            for identifier in state.visualOwners.keys {
                guard var owner = state.visualOwners[identifier],
                      sample.sequence >= owner.minimumSequence,
                      let waiter = owner.waiter
                else { continue }
                owner.waiter = nil
                owner.minimumSequence = sample.sequence &+ 1
                state.visualOwners[identifier] = owner
                waiters.append(waiter)
            }
            return waiters
        }
        for waiter in waiters { waiter.finish(with: .success(sample)) }
    }

    private func receive(_ producer: ScreenStreamProducerStatistics) {
        let context = state.withLock {
            state -> (ScreenStreamEpoch, [AndroidBoundedScreenStreamMailbox])? in
            guard !state.stopped,
                  let epoch = try? ScreenStreamEpoch(rawValue: state.epochRawValue)
            else { return nil }
            return (epoch, Array(state.videoMailboxes.values))
        }
        guard let context else { return }
        for mailbox in context.1 {
            mailbox.offer(.statistics(ScreenStreamStatistics(
                sampledAtMonotonicNanoseconds: clock.now(),
                epoch: context.0,
                producer: producer,
                subscriber: mailbox.statisticsSnapshot()
            )))
        }
    }

    /// Waits for the next sample. A cancelled caller leaves at once: the sample can take seconds
    /// (a screenshot over USB), and a deadline that fires meanwhile must not wait for it.
    private func latestVisualSample(for identifier: UUID) async throws -> PlatformVisualSample {
        let waiter = VisualSampleWait()
        let cancellation = TrailError(
            code: .cancelled,
            message: "The Android visual observation wait was cancelled."
        )
        return try await withTaskCancellationHandler {
            let result: Result<PlatformVisualSample, TrailError> = await withCheckedContinuation {
                continuation in
                waiter.install(continuation)
                guard !waiter.isFinished else { return }

                let disposition = state.withLock { state -> (PlatformVisualSample?, TrailError?, Bool) in
                    guard !state.stopped, var owner = state.visualOwners[identifier] else {
                        return (nil, state.terminalError ?? TrailError(
                            code: .cancelled,
                            message: "The Android visual observation subscription is closed."
                        ), false)
                    }
                    guard owner.waiter == nil else {
                        return (nil, TrailError(
                            code: .claimConflict,
                            message: "An Android visual subscription supports one pending latest call."
                        ), false)
                    }
                    if let sample = state.latestVisualSample,
                       sample.sequence >= owner.minimumSequence
                    {
                        owner.minimumSequence = sample.sequence &+ 1
                        state.visualOwners[identifier] = owner
                        return (sample, nil, false)
                    }
                    guard !waiter.isFinished else { return (nil, cancellation, false) }
                    owner.waiter = waiter
                    state.visualOwners[identifier] = owner
                    return (nil, nil, true)
                }
                if let sample = disposition.0 {
                    waiter.finish(with: .success(sample))
                } else if let error = disposition.1 {
                    waiter.finish(with: .failure(error))
                } else if disposition.2 {
                    source.requestVisualSample()
                }
            }
            return try result.get()
        } onCancel: {
            // Leave the owner first: a sample that lands meanwhile stays cached for the next call
            // instead of going to a waiter that is already finished.
            self.removeVisualWait(waiter, for: identifier)
            waiter.finish(with: .failure(cancellation))
        }
    }

    private func removeVisualWait(_ waiter: VisualWaiter, for identifier: UUID) {
        state.withLock { state in
            guard var owner = state.visualOwners[identifier], owner.waiter === waiter else { return }
            owner.waiter = nil
            state.visualOwners[identifier] = owner
        }
    }

    private func requestKeyframe() {
        let shouldRequest = state.withLock { state -> Bool in
            guard !state.stopped, state.sourceStarted, !state.keyframeRequestOutstanding else {
                return false
            }
            state.keyframeRequestOutstanding = true
            return true
        }
        if shouldRequest { source.requestKeyframe() }
    }

    private func removeVideoSubscriber(_ identifier: UUID) {
        let mailbox = state.withLock { $0.videoMailboxes.removeValue(forKey: identifier) }
        mailbox?.cancel()
    }

    private func removeVisualSubscriber(_ identifier: UUID) {
        let waiter = state.withLock { state -> VisualWaiter? in
            state.visualOwners.removeValue(forKey: identifier)?.waiter
        }
        waiter?.finish(with: .failure(TrailError(
            code: .cancelled,
            message: "The Android visual observation subscription is closed."
        )))
    }

    @discardableResult
    private func beginShutdown(
        throwing error: TrailError?
    ) -> Task<SessionTeardownReport, Never> {
        state.withLock { state in
            if let shutdownTask = state.shutdownTask { return shutdownTask }

            state.stopped = true
            state.terminalError = error
            let mailboxes = Array(state.videoMailboxes.values)
            let waiters = state.visualOwners.values.compactMap(\.waiter)
            let shouldStopSource = state.sourceStarted
            state.videoMailboxes.removeAll()
            state.visualOwners.removeAll()
            state.latestConfiguration = nil
            state.latestVisualSample = nil
            state.sourceStarted = false

            let source = self.source
            let task = Task<SessionTeardownReport, Never> {
                for mailbox in mailboxes {
                    if let error {
                        mailbox.finish(throwing: .producerFailure(error))
                    } else {
                        mailbox.cancel()
                    }
                }
                let visualError = error ?? TrailError(
                    code: .cancelled,
                    message: "The Android screen stream hub is closed."
                )
                for waiter in waiters { waiter.finish(with: .failure(visualError)) }

                guard shouldStopSource else {
                    return SessionTeardownReport(resourceAbsenceProven: true)
                }
                return await source.stop()
            }
            state.shutdownTask = task
            return task
        }
    }

    private static func acceptGeometry(_ geometry: ScreenGeometry, state: inout State) -> Bool {
        guard state.currentGeometry != geometry else { return false }
        state.currentGeometry = geometry
        state.epochRawValue = state.epochRawValue == .max ? 1 : state.epochRawValue + 1
        state.latestConfiguration = nil
        return true
    }

    private static func requireOpen(_ state: State) throws {
        guard !state.stopped else {
            throw state.terminalError ?? TrailError(
                code: .cancelled,
                message: "The Android screen stream hub is closed."
            )
        }
    }

    private static func encodedSequenceExhaustedError() -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "The Android encoded screen chunk sequence exhausted its sequence space."
        )
    }

    private static func trailError(_ error: any Error, message: String) -> TrailError {
        if let error = error as? TrailError { return error }
        return TrailError(
            code: .hostTransportUnavailable,
            message: message,
            retryable: true
        )
    }
}

private final class AndroidHubScreenStreamSubscription: PlatformScreenStreamSubscription,
    Sendable
{
    private let mailbox: AndroidBoundedScreenStreamMailbox
    private let onCancel: @Sendable () -> Void
    private let cancelled = Mutex(false)

    init(
        mailbox: AndroidBoundedScreenStreamMailbox,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.mailbox = mailbox
        self.onCancel = onCancel
    }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        try await mailbox.next()
    }

    func requestKeyframe() { mailbox.requestKeyframe() }

    func cancel() {
        let shouldCancel = cancelled.withLock { cancelled -> Bool in
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        if shouldCancel { onCancel() }
    }
}

private final class AndroidHubVisualObservationSubscription: PlatformVisualObservationSubscription,
    Sendable
{
    private let latestOperation: @Sendable () async throws -> PlatformVisualSample
    private let onCancel: @Sendable () -> Void
    private let cancelled = Mutex(false)

    init(
        latest: @escaping @Sendable () async throws -> PlatformVisualSample,
        onCancel: @escaping @Sendable () -> Void
    ) {
        latestOperation = latest
        self.onCancel = onCancel
    }

    func latest() async throws -> PlatformVisualSample {
        guard !cancelled.withLock({ $0 }) else {
            throw TrailError(
                code: .cancelled,
                message: "The Android visual observation subscription is closed."
            )
        }
        return try await latestOperation()
    }

    func cancel() {
        let shouldCancel = cancelled.withLock { cancelled -> Bool in
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        if shouldCancel { onCancel() }
    }
}

/// One pending `latest()` call. It can be finished by a sample, by the subscription closing or by
/// the caller's cancellation, in any order, and resumes its continuation exactly once.
private final class VisualSampleWait: Sendable {
    typealias Continuation = CheckedContinuation<
        Result<PlatformVisualSample, TrailError>, Never
    >

    private enum State {
        case pending
        case waiting(Continuation)
        case finished(Result<PlatformVisualSample, TrailError>)
    }

    private let state = Mutex<State>(.pending)

    var isFinished: Bool {
        state.withLock { state in
            if case .finished = state { return true }
            return false
        }
    }

    func install(_ continuation: Continuation) {
        let immediate = state.withLock { state -> Result<PlatformVisualSample, TrailError>? in
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .waiting:
                preconditionFailure("A visual sample wait continuation can only be installed once.")
            case let .finished(result):
                return result
            }
        }
        if let immediate { continuation.resume(returning: immediate) }
    }

    func finish(with result: Result<PlatformVisualSample, TrailError>) {
        let continuation = state.withLock { state -> Continuation? in
            switch state {
            case .pending:
                state = .finished(result)
                return nil
            case let .waiting(continuation):
                state = .finished(result)
                return continuation
            case .finished:
                return nil
            }
        }
        continuation?.resume(returning: result)
    }
}
