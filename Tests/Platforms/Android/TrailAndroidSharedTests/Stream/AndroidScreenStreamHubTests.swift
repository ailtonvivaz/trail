import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailAndroidShared

@Suite("R6-G Android screen stream hub")
struct AndroidScreenStreamHubTests {
    @Test("One warm source fans out and geometry creates a new decoder epoch")
    func fanOutAndGeometryEpoch() async throws {
        let source = FakeAndroidScreenStreamSource()
        let hub = AndroidScreenStreamHub(source: source)
        let portrait = try androidStreamTestGeometry(width: 100, height: 200, scale: 2)
        let landscape = try androidStreamTestGeometry(width: 200, height: 100, scale: 2)
        let first = try hub.openScreenStream(geometry: portrait)
        let second = try hub.openScreenStream(geometry: portrait)

        #expect(source.startCount == 1)
        #expect(source.startedGeometry == portrait)
        #expect(source.keyframeRequestCount == 1)
        source.emitPacket(kind: .configuration, geometry: portrait, byte: 1)
        source.emitPacket(kind: .keyframe, geometry: portrait, byte: 2)

        let firstConfiguration = try Self.chunk(try await first.next())
        let firstKeyframe = try Self.chunk(try await first.next())
        let secondConfiguration = try Self.chunk(try await second.next())
        let secondKeyframe = try Self.chunk(try await second.next())
        #expect(firstConfiguration.sequence == 1)
        #expect(firstKeyframe.sequence == 2)
        #expect(firstConfiguration.capturedAtMonotonicNanoseconds == 2)
        #expect(
            firstConfiguration.capturedAtMonotonicNanoseconds
                == firstKeyframe.capturedAtMonotonicNanoseconds
        )
        #expect(firstConfiguration.geometry == firstKeyframe.geometry)
        #expect(firstConfiguration.payload == Data([1]))
        #expect(secondConfiguration == firstConfiguration)
        #expect(secondKeyframe == firstKeyframe)
        #expect(firstConfiguration.epoch.rawValue == 1)
        #expect(firstKeyframe.epoch.rawValue == 1)
        #expect(secondConfiguration.epoch.rawValue == 1)
        #expect(secondKeyframe.epoch.rawValue == 1)

        source.emitPacket(kind: .configuration, geometry: landscape, byte: 3)
        source.emitPacket(kind: .keyframe, geometry: landscape, byte: 4)
        #expect(source.keyframeRequestCount == 1)
        let nextConfiguration = try Self.chunk(try await first.next())
        let nextKeyframe = try Self.chunk(try await first.next())
        #expect(nextConfiguration.kind == .configuration)
        #expect(nextKeyframe.kind == .keyframe)
        #expect(nextConfiguration.sequence == 3)
        #expect(nextKeyframe.sequence == 4)
        #expect(
            nextConfiguration.capturedAtMonotonicNanoseconds
                == nextKeyframe.capturedAtMonotonicNanoseconds
        )
        #expect(nextConfiguration.epoch.rawValue == 2)
        #expect(nextKeyframe.epoch.rawValue == 2)

        first.cancel()
        second.cancel()
        async let firstShutdown = hub.shutdown()
        async let repeatedShutdown = hub.shutdown()
        let reports = await (firstShutdown, repeatedShutdown)
        #expect(reports.0.resourceAbsenceProven)
        #expect(reports.1 == reports.0)
        #expect(source.stopCount == 1)
    }

    @Test("Explicit IDR after prior media publishes a fresh monotonic pair")
    func explicitKeyframeRemainsMonotonic() async throws {
        let source = FakeAndroidScreenStreamSource()
        let hub = AndroidScreenStreamHub(source: source)
        let geometry = try androidStreamTestGeometry(width: 100, height: 200)
        let stream = try hub.openScreenStream(geometry: geometry)

        source.emitPacket(kind: .configuration, geometry: geometry, byte: 1)
        source.emitPacket(kind: .keyframe, geometry: geometry, byte: 2)
        let initialConfiguration = try Self.chunk(try await stream.next())
        let initialKeyframe = try Self.chunk(try await stream.next())
        #expect(initialConfiguration.sequence == 1)
        #expect(initialKeyframe.sequence == 2)

        source.emitPacket(kind: .delta, geometry: geometry, byte: 3)
        let delta = try Self.chunk(try await stream.next())
        #expect(delta.kind == .delta)
        #expect(delta.sequence == 3)

        stream.requestKeyframe()
        #expect(source.keyframeRequestCount == 2)
        source.emitPacket(kind: .keyframe, geometry: geometry, byte: 4)
        let nextConfiguration = try Self.chunk(try await stream.next())
        let nextKeyframe = try Self.chunk(try await stream.next())
        #expect(nextConfiguration.kind == .configuration)
        #expect(nextConfiguration.sequence == 4)
        #expect(nextKeyframe.kind == .keyframe)
        #expect(nextKeyframe.sequence == 5)
        #expect(nextConfiguration.sequence > delta.sequence)
        #expect(nextConfiguration.sequence + 1 == nextKeyframe.sequence)
        #expect(
            nextConfiguration.capturedAtMonotonicNanoseconds
                == nextKeyframe.capturedAtMonotonicNanoseconds
        )
        #expect(nextConfiguration.payload == initialConfiguration.payload)

        stream.cancel()
        #expect((await hub.shutdown()).resourceAbsenceProven)
    }

    @Test("IDR without decoder configuration terminates the producer generation")
    func keyframeWithoutConfigurationTerminates() async throws {
        let source = FakeAndroidScreenStreamSource()
        let hub = AndroidScreenStreamHub(source: source)
        let geometry = try androidStreamTestGeometry(width: 100, height: 200)
        let stream = try hub.openScreenStream(geometry: geometry)

        source.emitPacket(kind: .keyframe, geometry: geometry, byte: 7)
        do {
            _ = try await stream.next()
            Issue.record("Expected the missing decoder configuration terminal.")
        } catch let terminal {
            #expect(terminal.disposition == .producerFailure)
            #expect(terminal.error.code == .hostTransportUnavailable)
        }
        #expect((await hub.shutdown()).resourceAbsenceProven)
    }

    @Test("Visual observations return a fresh bounded sample")
    func freshVisualObservation() async throws {
        let source = FakeAndroidScreenStreamSource()
        let hub = AndroidScreenStreamHub(source: source)
        let portrait = try androidStreamTestGeometry(width: 100, height: 200)
        let observation = try hub.openVisualObservation(geometry: portrait)

        source.emitVisual(geometry: portrait, value: 7)
        let first = try await observation.latest()
        #expect(first.epoch.rawValue == 1)
        #expect(first.sequence == 1)
        #expect(first.luma == Data(repeating: 7, count: VisualObservationLimits.sampleByteCount))

        source.emitVisual(geometry: portrait, value: 9)
        let second = try await observation.latest()
        #expect(second.sequence == 2)
        #expect(second.luma.first == 9)
        observation.cancel()
        let report = await hub.shutdown()
        #expect(report.resourceAbsenceProven)
    }

    @Test("A cancelled visual wait returns without waiting for a sample and leaves the next one usable")
    func cancelledVisualWait() async throws {
        let source = FakeAndroidScreenStreamSource()
        let hub = AndroidScreenStreamHub(source: source)
        let portrait = try androidStreamTestGeometry(width: 100, height: 200)
        let observation = try hub.openVisualObservation(geometry: portrait)

        let waiting = Task { try await observation.latest() }
        // The open requests one sample; the wait parked behind it requests another.
        while source.visualRequestCount < 2 { await Task.yield() }
        waiting.cancel()
        do {
            _ = try await waiting.value
            Issue.record("A cancelled visual wait must not return a sample.")
        } catch let error as TrailError {
            #expect(error.code == .cancelled)
        }

        source.emitVisual(geometry: portrait, value: 5)
        let next = try await observation.latest()
        #expect(next.luma.first == 5)
        observation.cancel()
        #expect((await hub.shutdown()).resourceAbsenceProven)
    }

    @Test("Producer failure is shared and teardown remains idempotent")
    func producerFailureAndTeardown() async throws {
        let source = FakeAndroidScreenStreamSource()
        let hub = AndroidScreenStreamHub(source: source)
        let stream = try hub.openScreenStream(
            geometry: androidStreamTestGeometry(width: 100, height: 200)
        )
        source.fail(TrailError(
            code: .hostTransportUnavailable,
            message: "the producer exited",
            retryable: true
        ))

        do {
            _ = try await stream.next()
            Issue.record("Expected the producer terminal.")
        } catch let terminal {
            #expect(terminal.disposition == .producerFailure)
            #expect(terminal.error.code == .hostTransportUnavailable)
        }
        let report = await hub.shutdown()
        stream.cancel()
        #expect(report.resourceAbsenceProven)
        #expect(source.stopCount == 1)
    }

    @Test("An inconclusive shutdown can prove absence on a later recovery")
    func recoveryAfterInconclusiveShutdown() async throws {
        let source = FakeAndroidScreenStreamSource()
        source.configureTeardown(
            stop: SessionTeardownReport(
                resourceAbsenceProven: false,
                failures: [CleanupFailure(
                    resource: "android-emulator-frames",
                    code: .hostTransportUnavailable,
                    message: "The initial reverse cleanup was inconclusive."
                )]
            ),
            recovery: SessionTeardownReport(resourceAbsenceProven: true)
        )
        let hub = AndroidScreenStreamHub(source: source)
        let stream = try hub.openScreenStream(
            geometry: androidStreamTestGeometry(width: 100, height: 200, scale: 2)
        )

        let initial = await hub.shutdown()
        #expect(!initial.resourceAbsenceProven)
        #expect(source.stopCount == 1)

        let recovered = await hub.recoverAbsence(guestSerial: nil)
        #expect(recovered.resourceAbsenceProven)
        #expect(source.recoveryCount == 1)

        let cached = await hub.recoverAbsence(guestSerial: nil)
        #expect(cached == recovered)
        #expect(source.recoveryCount == 1)
        stream.cancel()
    }

    private static func chunk(_ event: ScreenStreamEvent?) throws -> EncodedScreenChunk {
        guard case let .chunk(chunk) = event else {
            throw TrailError(code: .internal, message: "Expected an encoded chunk.")
        }
        return chunk
    }
}

private final class FakeAndroidScreenStreamSource: AndroidScreenStreamSourcing, Sendable {
    private struct State {
        var onEvent: (@Sendable (AndroidScreenStreamSourceEvent) -> Void)?
        var onTerminal: (@Sendable (TrailError) -> Void)?
        var starts = 0
        var stops = 0
        var keyframeRequests = 0
        var visualRequests = 0
        var timestamp: UInt64 = 0
        var declaredGeometry: ScreenGeometry?
        var stopReport = SessionTeardownReport(resourceAbsenceProven: true)
        var recoveryReport = SessionTeardownReport(resourceAbsenceProven: true)
        var recoveries = 0
    }

    private let state = Mutex(State())
    var startCount: Int { state.withLock { $0.starts } }
    var stopCount: Int { state.withLock { $0.stops } }
    var keyframeRequestCount: Int { state.withLock { $0.keyframeRequests } }
    var visualRequestCount: Int { state.withLock { $0.visualRequests } }
    var startedGeometry: ScreenGeometry? { state.withLock { $0.declaredGeometry } }
    var recoveryCount: Int { state.withLock { $0.recoveries } }

    func configureTeardown(
        stop: SessionTeardownReport,
        recovery: SessionTeardownReport
    ) {
        state.withLock { state in
            state.stopReport = stop
            state.recoveryReport = recovery
        }
    }

    func start(
        declaredGeometry: ScreenGeometry,
        onEvent: @escaping @Sendable (AndroidScreenStreamSourceEvent) -> Void,
        onTerminal: @escaping @Sendable (TrailError) -> Void
    ) throws {
        state.withLock { state in
            state.starts += 1
            state.declaredGeometry = declaredGeometry
            state.onEvent = onEvent
            state.onTerminal = onTerminal
        }
    }

    func requestKeyframe() { state.withLock { $0.keyframeRequests += 1 } }
    func requestVisualSample() { state.withLock { $0.visualRequests += 1 } }

    func stop() async -> SessionTeardownReport {
        state.withLock { state -> SessionTeardownReport in
            state.stops += 1
            state.onEvent = nil
            state.onTerminal = nil
            return state.stopReport
        }
    }

    func recoverAbsence(guestSerial _: String?) async -> SessionTeardownReport {
        state.withLock { state in
            state.recoveries += 1
            return state.recoveryReport
        }
    }

    @discardableResult
    func emitPacket(
        kind: ScreenStreamChunkKind,
        geometry: ScreenGeometry,
        byte: UInt8
    ) -> UInt64 {
        let emission = state.withLock { state -> (
            (@Sendable (AndroidScreenStreamSourceEvent) -> Void)?, UInt64
        ) in
            state.timestamp += 1
            return (state.onEvent, state.timestamp)
        }
        emission.0?(.packet(AndroidScreenStreamPacket(
            kind: kind,
            format: .annexB,
            capturedAtMonotonicNanoseconds: emission.1,
            geometry: geometry,
            payload: Data([byte])
        )))
        return emission.1
    }

    func emitVisual(geometry: ScreenGeometry, value: UInt8) {
        let emission = state.withLock { state -> (
            (@Sendable (AndroidScreenStreamSourceEvent) -> Void)?, UInt64
        ) in
            state.timestamp += 1
            return (state.onEvent, state.timestamp)
        }
        emission.0?(.visual(AndroidScreenStreamVisualFrame(
            capturedAtMonotonicNanoseconds: emission.1,
            geometry: geometry,
            luma: Data(repeating: value, count: VisualObservationLimits.sampleByteCount)
        )))
    }

    func fail(_ error: TrailError) {
        let terminal = state.withLock { $0.onTerminal }
        terminal?(error)
    }
}
