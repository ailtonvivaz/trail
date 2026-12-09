import Foundation
import TrailTools

public enum IOSCameraRuntimeError: Error, Equatable, Sendable {
    case invalidSource(String)
    case hostCameraUnauthorized(CameraHostAuthorization)
    case producerFailed(String)
    case unknownPreparation(UUID)
    case stalePreparation(expectedGeneration: UInt64, actualGeneration: UInt64)
    case rollbackFailed(operation: String, rollback: String)
}

public enum IOSCameraRuntimePhase: String, Codable, Equatable, Sendable {
    case off
    case prepared
    case standby
    case running
    case released
    case failed
}

public struct IOSCameraRuntimeSnapshot: Equatable, Sendable {
    public let phase: IOSCameraRuntimePhase
    public let source: IOSCameraRuntimeSource?
    public let generation: UInt64
    public let diagnostic: String?
    public let health: CameraProducerHealth

    public init(
        phase: IOSCameraRuntimePhase,
        source: IOSCameraRuntimeSource?,
        generation: UInt64,
        diagnostic: String?,
        health: CameraProducerHealth
    ) {
        self.phase = phase
        self.source = source
        self.generation = generation
        self.diagnostic = diagnostic
        self.health = health
    }
}

public struct IOSCameraRuntimePreparation: Hashable, Sendable {
    public let id: UUID
    public let baseGeneration: UInt64

    init(id: UUID, baseGeneration: UInt64) {
        self.id = id
        self.baseGeneration = baseGeneration
    }
}

/// Owns the one host-side producer allowed for an iOS Simulator device.
///
/// Source replacement is explicitly split into prepare and commit. Preparation validates and
/// allocates the candidate without mutating the active producer. Commit quiesces the old producer,
/// starts the candidate, and restores the previous producer if the candidate fails. A failed
/// restore is terminal and reports both failures instead of claiming the old source stayed active.
public actor IOSSimulatorCameraRuntime {
    public typealias ProducerFactory = @Sendable (
        IOSCameraRuntimeSource,
        CameraPixelGeometry,
        CameraFrameArena
    ) async throws -> any CameraFrameProducing

    private struct Entry {
        let source: IOSCameraRuntimeSource
        let producer: any CameraFrameProducing
        let geometry: CameraPixelGeometry
        let arena: CameraFrameArena
    }

    private struct PreparedEntry {
        let baseGeneration: UInt64
        let entry: Entry
    }

    /// The relay of the active producer's `healthChanges` into this runtime's own signal.
    private struct ProducerWatch {
        let producer: ObjectIdentifier
        let relay: Task<Void, Never>
    }

    private var generation: UInt64 = 0
    private var phase: IOSCameraRuntimePhase = .off
    private var active: Entry?
    private var prepared: [UUID: PreparedEntry] = [:]
    private var diagnostic: String?
    private var mutationLocked = false
    private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
    private let factory: ProducerFactory
    private let healthSignal = ChangeSignal<Int>()
    private var producerWatch: ProducerWatch?

    public init(factory: ProducerFactory? = nil) {
        self.factory = factory ?? Self.makeProducer
    }

    /// Validates a source and allocates its producer without stopping or replacing the active one.
    public func prepare(
        source: IOSCameraRuntimeSource,
        geometry: CameraPixelGeometry,
        frameURL: URL
    ) async throws -> IOSCameraRuntimePreparation {
        let baseGeneration = generation
        let arena = CameraFrameArena(fileURL: frameURL)
        let candidate = try await factory(source, geometry, arena)
        do {
            try await candidate.prepare()
        } catch {
            await candidate.stop()
            throw error
        }
        do {
            try Task.checkCancellation()
        } catch {
            await candidate.stop()
            throw error
        }
        guard baseGeneration == generation else {
            await candidate.stop()
            throw IOSCameraRuntimeError.stalePreparation(
                expectedGeneration: baseGeneration,
                actualGeneration: generation
            )
        }

        let id = UUID()
        let token = IOSCameraRuntimePreparation(id: id, baseGeneration: baseGeneration)
        prepared[id] = PreparedEntry(
            baseGeneration: baseGeneration,
            entry: Entry(
                source: source,
                producer: candidate,
                geometry: geometry,
                arena: arena
            )
        )
        if active == nil { phase = .prepared }
        diagnostic = nil
        return token
    }

    /// Atomically replaces the active producer. Only a token prepared against the current
    /// generation can commit. When `startImmediately` is false for a live source (webcam/video),
    /// the source is armed in `.standby` without starting host capture until the app opens the camera.
    @discardableResult
    public func commit(
        _ token: IOSCameraRuntimePreparation,
        startImmediately: Bool = true
    ) async throws -> IOSCameraRuntimeSnapshot {
        await acquireMutation()
        defer { releaseMutation() }
        guard let candidate = prepared.removeValue(forKey: token.id) else {
            throw IOSCameraRuntimeError.unknownPreparation(token.id)
        }
        guard candidate.baseGeneration == generation,
              token.baseGeneration == candidate.baseGeneration
        else {
            await candidate.entry.producer.stop()
            throw IOSCameraRuntimeError.stalePreparation(
                expectedGeneration: candidate.baseGeneration,
                actualGeneration: generation
            )
        }

        let previous = active
        let previousPhase = phase
        if let previous { await previous.producer.stop() }
        let shouldStart = startImmediately || candidate.entry.source.isStatic
        do {
            try Task.checkCancellation()
            if shouldStart {
                try await candidate.entry.producer.start()
            }
            try Task.checkCancellation()
            active = candidate.entry
            watchActiveProducer()
            generation = nextGeneration()
            phase = shouldStart ? .running : .standby
            diagnostic = nil
            await discardPreparedBeforeCurrentGeneration()
            return await snapshot()
        } catch {
            await candidate.entry.producer.stop()
            var rollbackFailure: Error?
            if let previous {
                if previousPhase == .standby && !previous.source.isStatic {
                    active = previous
                    watchActiveProducer()
                    phase = .standby
                } else {
                    do {
                        try await previous.producer.start()
                        active = previous
                        watchActiveProducer()
                        phase = .running
                    } catch {
                        rollbackFailure = error
                    }
                }
            } else {
                active = nil
                phase = .off
            }
            if let rollbackFailure {
                active = nil
                watchActiveProducer()
                generation = nextGeneration()
                phase = .failed
                diagnostic = "Camera source replacement failed: \(error); rollback failed: \(rollbackFailure)"
                throw IOSCameraRuntimeError.rollbackFailed(
                    operation: String(describing: error),
                    rollback: String(describing: rollbackFailure)
                )
            } else {
                diagnostic = "Camera source replacement failed and was rolled back: \(error)"
                throw error
            }
        }
    }

    /// Starts or stops a retained live producer (webcam/video) to match whether the target app
    /// currently has an open capture session. Static images remain published in the arena.
    @discardableResult
    public func setCaptureDemanded(_ demanded: Bool) async -> IOSCameraRuntimeSnapshot {
        await acquireMutation()
        defer { releaseMutation() }
        guard let active, !active.source.isStatic else { return await snapshot() }
        if demanded {
            guard phase == .standby else { return await snapshot() }
            do {
                try await active.producer.start()
                phase = .running
                diagnostic = nil
            } catch {
                await active.producer.stop()
                phase = .failed
                diagnostic = String(describing: error)
                healthSignal.notifyAll()
            }
        } else {
            guard phase == .running else { return await snapshot() }
            await active.producer.stop()
            phase = .standby
            diagnostic = nil
        }
        return await snapshot()
    }

    /// Discards a prepared candidate. This is idempotent so cancellation and caller cleanup can
    /// converge safely.
    public func rollback(_ token: IOSCameraRuntimePreparation) async {
        await acquireMutation()
        defer { releaseMutation() }
        guard let candidate = prepared.removeValue(forKey: token.id) else { return }
        await candidate.entry.producer.stop()
        if active == nil, prepared.isEmpty { phase = .off }
    }

    /// Stops live work while retaining the desired source for a later restart.
    @discardableResult
    public func release() async -> IOSCameraRuntimeSnapshot {
        await acquireMutation()
        defer { releaseMutation() }
        if let active { await active.producer.stop() }
        phase = active == nil ? .off : .released
        diagnostic = nil
        return await snapshot()
    }

    /// Restarts only the retained producer. Hook configuration and guest ownership remain outside
    /// this actor and are deliberately untouched.
    @discardableResult
    public func restart() async throws -> IOSCameraRuntimeSnapshot {
        await acquireMutation()
        defer { releaseMutation() }
        guard let active else { return await snapshot() }
        await active.producer.stop()
        do {
            try await active.producer.prepare()
            try await active.producer.start()
            phase = .running
            diagnostic = nil
            return await snapshot()
        } catch {
            phase = .failed
            diagnostic = String(describing: error)
            throw error
        }
    }

    /// Stops all candidates and forgets the desired source. Repeated calls are safe.
    @discardableResult
    public func clear() async -> IOSCameraRuntimeSnapshot {
        await acquireMutation()
        defer { releaseMutation() }
        let changed = active != nil || !prepared.isEmpty || phase != .off
        let pending = prepared.values.map(\.entry.producer)
        prepared.removeAll(keepingCapacity: false)
        for producer in pending { await producer.stop() }
        if let active { await active.producer.stop() }
        active = nil
        watchActiveProducer()
        if changed { generation = nextGeneration() }
        phase = .off
        diagnostic = nil
        return await snapshot()
    }

    public func health() async -> IOSCameraRuntimeSnapshot {
        await snapshot()
    }

    /// Signals each time the active producer's health may have changed on its own (it failed,
    /// recovered, or lost its source) until the stream is dropped or its consumer is cancelled.
    /// Lifecycle calls on this runtime do not signal: their callers report what they did. A signal
    /// carries no value; the observer reads `health()` again.
    public nonisolated func healthChanges() -> AsyncStream<Void> {
        healthSignal.changes()
    }

    /// Signals the health observers without a producer change: something outside the producer
    /// that the reported state depends on changed (the app process that carried the hook exited),
    /// so observers read `health()` and the provider's own checks again.
    public nonisolated func signalExternalChange() {
        healthSignal.notifyAll()
    }

    /// Finite observation of the exact arena currently owned by the active producer.
    /// A missing source or not-yet-published frame is represented as `nil`.
    public func preview(_ request: CameraPreviewRequest) async throws -> CameraPreviewFrame? {
        try Task.checkCancellation()
        guard let active, let frame = try active.arena.currentFrame() else { return nil }
        return try await CameraFrameInspector.preview(
            frame: frame,
            geometry: active.geometry,
            request: request
        )
    }

    /// Uses the same QR-only CoreImage detector as the injected guest hook.
    /// No current frame is distinct from a current frame containing no readable codes.
    public func readCodes() async throws -> [CameraFrameCode]? {
        try Task.checkCancellation()
        guard let active, let frame = try active.arena.currentFrame() else { return nil }
        return try await CameraFrameInspector.codes(frame: frame, geometry: active.geometry)
    }

    private func snapshot() async -> IOSCameraRuntimeSnapshot {
        let health = if let active { await active.producer.health() } else { CameraProducerHealth.idle }
        return IOSCameraRuntimeSnapshot(
            phase: phase,
            source: active?.source,
            generation: generation,
            diagnostic: diagnostic,
            health: health
        )
    }

    /// Relays the active producer's health signal, and only its: a replaced or cleared producer's
    /// relay is cancelled, so a late failure of a stopped producer never reaches an observer.
    private func watchActiveProducer() {
        let current = active.map { ObjectIdentifier($0.producer as AnyObject) }
        if let producerWatch, producerWatch.producer == current { return }
        producerWatch?.relay.cancel()
        producerWatch = nil
        guard let producer = active?.producer, let current else { return }
        let changes = producer.healthChanges()
        let signal = healthSignal
        producerWatch = ProducerWatch(
            producer: current,
            relay: Task {
                for await _ in changes { signal.notifyAll() }
            }
        )
    }

    private func discardPreparedBeforeCurrentGeneration() async {
        let stale = prepared.filter { $0.value.baseGeneration != generation }
        for (id, entry) in stale {
            prepared.removeValue(forKey: id)
            await entry.entry.producer.stop()
        }
    }

    private func nextGeneration() -> UInt64 {
        let next = generation &+ 1
        return next == 0 ? 1 : next
    }

    /// Actor methods are reentrant at each `await`; this gate serializes lifecycle mutations while
    /// still allowing read-only health snapshots to proceed.
    private func acquireMutation() async {
        if !mutationLocked {
            mutationLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            mutationWaiters.append(continuation)
        }
    }

    private func releaseMutation() {
        if mutationWaiters.isEmpty {
            mutationLocked = false
        } else {
            mutationWaiters.removeFirst().resume()
        }
    }

    private static func makeProducer(
        source: IOSCameraRuntimeSource,
        geometry: CameraPixelGeometry,
        arena: CameraFrameArena
    ) async throws -> any CameraFrameProducing {
        switch source {
        case let .image(fileURL, fit, mirror):
            return CameraImageProducer(
                fileURL: fileURL,
                fit: fit,
                mirror: mirror,
                geometry: geometry,
                arena: arena
            )
        case let .video(fileURL, fit, mirror):
            return CameraVideoProducer(
                fileURL: fileURL,
                fit: fit,
                mirror: mirror,
                geometry: geometry,
                arena: arena
            )
        case let .webcam(deviceID, fit, mirror):
            return CameraWebcamProducer(
                deviceID: deviceID,
                fit: fit,
                mirror: mirror,
                geometry: geometry,
                arena: arena
            )
        }
    }
}
