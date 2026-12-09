import Foundation
import NIOCore
import TrailRuntime
import TrailTools

struct NetworkConditionerClock: Sendable {
    let nowNanoseconds: @Sendable () -> UInt64

    static let monotonic = Self {
        DispatchTime.now().uptimeNanoseconds
    }
}

struct NetworkConditionWait: @unchecked Sendable {
    let future: EventLoopFuture<Void>
    private let cancellation: @Sendable () -> Void

    init(
        future: EventLoopFuture<Void>,
        cancellation: @escaping @Sendable () -> Void
    ) {
        self.future = future
        self.cancellation = cancellation
    }

    func cancel() {
        cancellation()
    }
}

struct NetworkConditionWaitScheduler: Sendable {
    let schedule: @Sendable (_ nanoseconds: UInt64, _ eventLoop: any EventLoop) -> NetworkConditionWait

    static let nio = Self { nanoseconds, eventLoop in
        guard nanoseconds > 0 else {
            return NetworkConditionWait(
                future: eventLoop.makeSucceededVoidFuture(),
                cancellation: {}
            )
        }
        let clamped = Int64(min(nanoseconds, UInt64(Int64.max)))
        let scheduled = eventLoop.scheduleTask(in: .nanoseconds(clamped)) {}
        return NetworkConditionWait(
            future: scheduled.futureResult,
            cancellation: { scheduled.cancel() }
        )
    }
}

enum NetworkConditionRejection: Equatable, Sendable {
    case offline
    case loss

    var code: String {
        switch self {
        case .offline: "NETWORK_OFFLINE"
        case .loss: "NETWORK_LOSS"
        }
    }

    var message: String {
        switch self {
        case .offline: "Request blocked by the active offline Network condition."
        case .loss: "Request dropped by the active Network condition."
        }
    }
}

struct NetworkConditionRuntimeState: Equatable, Sendable {
    let condition: NetworkCondition
    let generation: UInt64
}

/// Records only delays the proxy actually imposed. It never fabricates DNS/connect/TLS phases;
/// unobserved upstream processing remains represented by `totalMilliseconds` alone.
final class NetworkConditionTimingRecorder: @unchecked Sendable {
    private struct Measurement {
        var startNanoseconds: UInt64
        var durationNanoseconds: UInt64
    }

    private let startedAtNanoseconds: UInt64
    private let lock = NSLock()
    private var measurements: [NetworkTimingPhaseKind: Measurement] = [:]

    init(startedAtNanoseconds: UInt64) {
        self.startedAtNanoseconds = startedAtNanoseconds
    }

    func record(
        _ kind: NetworkTimingPhaseKind,
        delayNanoseconds: UInt64,
        beganAtNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        guard delayNanoseconds > 0 else { return }
        lock.withLock {
            let start = beganAtNanoseconds >= startedAtNanoseconds
                ? beganAtNanoseconds - startedAtNanoseconds
                : 0
            if var current = measurements[kind] {
                current.startNanoseconds = min(current.startNanoseconds, start)
                let (duration, overflow) = current.durationNanoseconds.addingReportingOverflow(
                    delayNanoseconds
                )
                current.durationNanoseconds = overflow ? UInt64.max : duration
                measurements[kind] = current
            } else {
                measurements[kind] = Measurement(
                    startNanoseconds: start,
                    durationNanoseconds: delayNanoseconds
                )
            }
        }
    }

    func phases() throws -> [NetworkTimingPhase] {
        let snapshot = lock.withLock { measurements }
        return try [
            NetworkTimingPhaseKind.upload,
            .wait,
            .download,
        ].compactMap { kind in
            guard let measurement = snapshot[kind] else { return nil }
            return try NetworkTimingPhase(
                kind: kind,
                startMilliseconds: Double(measurement.startNanoseconds) / 1_000_000,
                durationMilliseconds: Double(measurement.durationNanoseconds) / 1_000_000
            )
        }
    }
}

/// One immutable condition snapshot for a flow. Upload/download gates are intentionally shared
/// with sibling flows admitted under the same generation, so one traffic has one bandwidth budget
/// per direction rather than one full budget per request.
struct NetworkFlowConditioner: Sendable {
    let condition: NetworkCondition
    let generation: UInt64
    let rejection: NetworkConditionRejection?

    private let upload: NetworkAggregateBandwidthGate
    private let download: NetworkAggregateBandwidthGate

    init(
        condition: NetworkCondition,
        generation: UInt64,
        rejection: NetworkConditionRejection?,
        upload: NetworkAggregateBandwidthGate,
        download: NetworkAggregateBandwidthGate
    ) {
        self.condition = condition
        self.generation = generation
        self.rejection = rejection
        self.upload = upload
        self.download = download
    }

    func reserveUpload(byteCount: Int) -> UInt64 {
        upload.reserve(byteCount: byteCount)
    }

    func reserveRoundTrip() -> UInt64 {
        UInt64(condition.latencyMilliseconds) * 1_000_000
    }

    func reserveDownload(byteCount: Int) -> UInt64 {
        download.reserve(byteCount: byteCount)
    }
}

final class NetworkConditionCoordinator: @unchecked Sendable {
    private struct State {
        var condition: NetworkCondition
        var generation: UInt64
        var upload: NetworkAggregateBandwidthGate
        var download: NetworkAggregateBandwidthGate
    }

    private let clock: NetworkConditionerClock
    private let randomUnitInterval: @Sendable () -> Double
    private let lock = NSLock()
    private var state: State

    init(
        clock: NetworkConditionerClock = .monotonic,
        randomUnitInterval: @escaping @Sendable () -> Double = {
            Double.random(in: 0 ..< 1)
        }
    ) {
        self.clock = clock
        self.randomUnitInterval = randomUnitInterval
        let condition = NetworkCondition.unlimited
        state = State(
            condition: condition,
            generation: 0,
            upload: NetworkAggregateBandwidthGate(kbps: condition.upKbps, clock: clock),
            download: NetworkAggregateBandwidthGate(kbps: condition.downKbps, clock: clock)
        )
    }

    func apply(_ condition: NetworkCondition) throws -> NetworkConditionRuntimeState {
        try lock.withLock {
            let (generation, overflow) = state.generation.addingReportingOverflow(1)
            guard !overflow else {
                throw TrailError(
                    code: .internal,
                    message: "Network condition generation is exhausted."
                )
            }
            state = State(
                condition: condition,
                generation: generation,
                upload: NetworkAggregateBandwidthGate(kbps: condition.upKbps, clock: clock),
                download: NetworkAggregateBandwidthGate(kbps: condition.downKbps, clock: clock)
            )
            return NetworkConditionRuntimeState(condition: condition, generation: generation)
        }
    }

    func clear() throws -> NetworkConditionRuntimeState {
        try apply(.unlimited)
    }

    func current() -> NetworkConditionRuntimeState {
        lock.withLock {
            NetworkConditionRuntimeState(
                condition: state.condition,
                generation: state.generation
            )
        }
    }

    func admitFlow() -> NetworkFlowConditioner {
        lock.withLock {
            let rejection: NetworkConditionRejection?
            if state.condition.offline {
                rejection = .offline
            } else if state.condition.loss > 0,
                      randomUnitInterval() < state.condition.loss
            {
                rejection = .loss
            } else {
                rejection = nil
            }
            return NetworkFlowConditioner(
                condition: state.condition,
                generation: state.generation,
                rejection: rejection,
                upload: state.upload,
                download: state.download
            )
        }
    }
}

final class NetworkAggregateBandwidthGate: @unchecked Sendable {
    private let kbps: Int
    private let clock: NetworkConditionerClock
    private let lock = NSLock()
    private var availableAtNanoseconds: UInt64 = 0

    init(kbps: Int, clock: NetworkConditionerClock) {
        self.kbps = kbps
        self.clock = clock
    }

    func reserve(byteCount: Int) -> UInt64 {
        guard byteCount > 0, kbps > 0 else { return 0 }
        return lock.withLock {
            let now = clock.nowNanoseconds()
            let startsAt = max(now, availableAtNanoseconds)
            let transfer = Self.transferNanoseconds(byteCount: byteCount, kbps: kbps)
            let (candidate, overflow) = startsAt.addingReportingOverflow(transfer)
            let finishesAt = overflow ? UInt64.max : candidate
            availableAtNanoseconds = finishesAt
            return finishesAt >= now ? finishesAt - now : UInt64.max
        }
    }

    private static func transferNanoseconds(byteCount: Int, kbps: Int) -> UInt64 {
        // bytes * 8 / kbps yields milliseconds because kbps is kilobits/second.
        let nanoseconds = (Double(byteCount) * 8 / Double(kbps)) * 1_000_000
        guard nanoseconds.isFinite, nanoseconds < Double(UInt64.max) else {
            return UInt64.max
        }
        return UInt64(nanoseconds.rounded(.up))
    }
}
