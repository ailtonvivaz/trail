import Foundation
import Synchronization
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// Turns the library's log channel events into the provider's bounded event stream.
///
/// `handle` is called on the generation's thread and never blocks: it decodes, maps and yields into an
/// `AsyncThrowingStream` with a bounded buffer. When the consumer is too slow the buffer drops the newest
/// events and the loss is counted and told as one `.dropped` event as soon as there is room again, so a gap is
/// never silent. Drops the library itself reported (its queue was full) and undecodable packets are told the same
/// way, before the entries of the batch that carried the counts.
///
/// Every entry it maps also goes into the generation's log ring (`ring`), so a later backfill sees what an open
/// follow saw even when the consumer was too slow to take it. The ring keeps its own count of what it saw: the
/// consumer's buffer drops never reach it.
final class IOSDeviceLogFollowPump: Sendable {
    private let state: Mutex<State>
    private let ring: IOSDeviceLogRing?

    private struct State {
        var emitter: IOSDeviceLogEmitter
    }

    init(
        continuation: AsyncThrowingStream<LogFollowProviderEvent, any Error>.Continuation,
        deviceID: DeviceID,
        ring: IOSDeviceLogRing? = nil
    ) {
        state = Mutex(State(emitter: IOSDeviceLogEmitter(continuation: continuation, deviceID: deviceID)))
        self.ring = ring
    }

    func handle(_ event: IOSDeviceChannelEvent) {
        state.withLock { state in
            switch event {
            case let .element(data):
                let items = state.emitter.emit(batchData: data)
                ring?.append(items)
            case let .ended(failure):
                state.emitter.finish(failure: failure)
            case let .issue(detail):
                IOSDeviceToolsLog.logs.debug("log channel issue", ["detail": .private(detail)])
            }
        }
    }

    /// Ends the stream (the consumer closed it). Idempotent.
    func finish() {
        state.withLock { $0.emitter.finish(failure: nil) }
    }
}

struct IOSDeviceLogEmitter {
    private let continuation: AsyncThrowingStream<LogFollowProviderEvent, any Error>.Continuation
    private let deviceID: DeviceID
    private var pendingOverflowCount = 0
    private var finished = false

    init(
        continuation: AsyncThrowingStream<LogFollowProviderEvent, any Error>.Continuation,
        deviceID: DeviceID
    ) {
        self.continuation = continuation
        self.deviceID = deviceID
    }

    /// Tells the batch to the consumer and returns the entries it mapped, for the ring. A finished emitter still maps
    /// nothing: the follow is over and so is its feed.
    @discardableResult
    mutating func emit(batchData: Data) -> [IOSDeviceLogRing.Item] {
        guard !finished else { return [] }
        let batch: IOSDeviceLogBatch
        do {
            batch = try IOSDeviceLogBatch.decode(batchData)
        } catch {
            IOSDeviceToolsLog.logs.debug(
                "a device log batch could not be decoded",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            emitDrop(count: 1, reason: .malformedSourceLine)
            return []
        }
        if batch.dropped > 0 { emitDrop(count: batch.dropped, reason: .bufferOverflow) }
        if batch.malformed > 0 { emitDrop(count: batch.malformed, reason: .malformedSourceLine) }
        var items: [IOSDeviceLogRing.Item] = []
        items.reserveCapacity(batch.entries.count)
        for record in batch.entries {
            let entry = IOSDeviceLogRecordMapper.entry(from: record)
            items.append(IOSDeviceLogRing.Item(pid: record.pid, processPath: record.processPath, entry: entry))
            emit(.entry(entry))
        }
        return items
    }

    mutating func finish(failure: IOSDeviceServiceFailure?) {
        guard !finished else { return }
        flushOverflow(force: true)
        finished = true
        continuation.finish(throwing: failure.map {
            IOSDeviceLogsErrors.trailError($0, operation: "log follow", deviceID: deviceID)
        })
    }

    private mutating func emitDrop(count: Int, reason: LogFollowDropReason) {
        guard let drop = try? LogFollowDrop(count: count, reason: reason) else { return }
        emit(.dropped(drop))
    }

    private mutating func emit(_ event: LogFollowProviderEvent) {
        guard !finished else { return }
        flushOverflow(force: false)
        switch continuation.yield(event) {
        case .enqueued:
            break
        case .dropped:
            pendingOverflowCount = pendingOverflowCount == Int.max ? Int.max : pendingOverflowCount + 1
        case .terminated:
            finished = true
        @unknown default:
            break
        }
    }

    /// Tells the entries the full buffer dropped, once there is room for the notice.
    private mutating func flushOverflow(force: Bool) {
        guard pendingOverflowCount > 0, let drop = try? LogFollowDrop(count: pendingOverflowCount, reason: .bufferOverflow)
        else { return }
        switch continuation.yield(.dropped(drop)) {
        case .enqueued:
            pendingOverflowCount = 0
        case .dropped:
            if force {
                IOSDeviceToolsLog.logs.debug(
                    "the final log overflow notice did not fit the buffer",
                    ["count": .public(pendingOverflowCount)]
                )
            }
        case .terminated:
            finished = true
        @unknown default:
            break
        }
    }
}
