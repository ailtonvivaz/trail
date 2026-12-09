import TrailRuntime

private let daemonScreenStreamDurationHistogramUpperBounds: [UInt64] = [
    1_000_000,
    2_000_000,
    4_000_000,
    8_000_000,
    16_000_000,
    33_000_000,
    50_000_000,
    100_000_000,
    150_000_000,
    250_000_000,
    500_000_000,
    1_000_000_000,
    3_000_000_000,
    10_000_000_000,
    .max,
]

struct DaemonScreenStreamDurationHistogramSnapshot: Sendable, Hashable {
    let sampleCount: UInt64
    let totalNanoseconds: UInt64
    let maximumNanoseconds: UInt64
    let cumulativeBucketCounts: [UInt64]
}

struct DaemonScreenStreamTransportStatisticsSnapshot: Sendable, Hashable {
    let writtenMediaCount: UInt64
    let writtenMediaByteCount: UInt64
    let bufferedElementCount: UInt64
    let bufferedByteCount: UInt64
    let writeInFlightCount: UInt64
    let pendingSendCount: UInt64
    let activeStreamTaskCount: UInt64
    let queueNanoseconds: DaemonScreenStreamDurationHistogramSnapshot
    let writeNanoseconds: DaemonScreenStreamDurationHistogramSnapshot
}

/// A one-element bounded handoff between the control/media readers and the sole WebSocket writer.
/// A producer that finds the bound full waits for the writer to take an element (backpressure:
/// a device that hands frames over in bursts, as a physical iPhone over its tunnel does, must not
/// cost the connection). Waiters are bounded by `maximumWaitingSenders` (one per producer task);
/// one more is rejected, and finishing or aborting rejects every waiter, so the transport can
/// close the connection. Messages are never retained in an unbounded continuation queue.
actor DaemonScreenStreamOutboundMailbox<Element: Sendable> {
    private struct BufferedElement {
        let element: Element
        let enqueuedAtMonotonicNanoseconds: UInt64
        let byteCount: Int
        let mediaCount: Int
    }

    /// A producer parked for room. `elementBytes` lets the mailbox wake only a waiter that can
    /// actually proceed: an element above `maximumBufferedBytes` never fits the buffer, so it is
    /// woken only when the writer parks in `next()` and can take it directly.
    private struct CapacityWaiter {
        let continuation: CheckedContinuation<Bool, Never>
        let elementBytes: Int
    }

    private struct DurationHistogram {
        var sampleCount: UInt64 = 0
        var totalNanoseconds: UInt64 = 0
        var maximumNanoseconds: UInt64 = 0
        var cumulativeBucketCounts = Array(
            repeating: UInt64(0),
            count: daemonScreenStreamDurationHistogramUpperBounds.count
        )

        mutating func record(_ duration: UInt64) {
            sampleCount &+= 1
            totalNanoseconds = totalNanoseconds.addingReportingOverflow(duration).overflow
                ? .max
                : totalNanoseconds + duration
            maximumNanoseconds = max(maximumNanoseconds, duration)
            for index in cumulativeBucketCounts.indices
                where duration <= daemonScreenStreamDurationHistogramUpperBounds[index]
            {
                cumulativeBucketCounts[index] &+= 1
            }
        }

        var snapshot: DaemonScreenStreamDurationHistogramSnapshot {
            .init(
                sampleCount: sampleCount,
                totalNanoseconds: totalNanoseconds,
                maximumNanoseconds: maximumNanoseconds,
                cumulativeBucketCounts: cumulativeBucketCounts
            )
        }
    }

    private let capacity: Int
    private let maximumBufferedBytes: Int
    private let maximumElementBytes: Int
    private let byteCount: @Sendable (Element) -> Int
    private let mediaCount: @Sendable (Element) -> Int
    private let clock: any RuntimeClock
    private var buffered: [BufferedElement]
    private var bufferedBytes = 0
    private var receiver: CheckedContinuation<Element?, Never>?
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var capacityWaiters: [CapacityWaiter] = []
    private let maximumWaitingSenders: Int
    private var finishing = false
    private var writerHasInFlightElement = false
    private var inFlightStartedAtMonotonicNanoseconds: UInt64?
    private var inFlightByteCount = 0
    private var inFlightMediaCount = 0
    private var writtenMediaCount: UInt64 = 0
    private var writtenMediaByteCount: UInt64 = 0
    private var activeStreamTaskCount: UInt64 = 0
    private var queueNanoseconds = DurationHistogram()
    private var writeNanoseconds = DurationHistogram()

    init(
        capacity: Int,
        maximumBufferedBytes: Int,
        maximumElementBytes: Int? = nil,
        byteCount: @escaping @Sendable (Element) -> Int,
        mediaCount: @escaping @Sendable (Element) -> Int = { _ in 0 },
        maximumWaitingSenders: Int = 4,
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        precondition(capacity > 0 && maximumBufferedBytes > 0)
        let resolvedMaximumElementBytes = maximumElementBytes ?? maximumBufferedBytes
        precondition(resolvedMaximumElementBytes >= maximumBufferedBytes)
        var initialBuffer: [BufferedElement] = []
        initialBuffer.reserveCapacity(capacity)
        self.capacity = capacity
        self.maximumBufferedBytes = maximumBufferedBytes
        self.maximumElementBytes = resolvedMaximumElementBytes
        self.byteCount = byteCount
        self.mediaCount = mediaCount
        self.maximumWaitingSenders = maximumWaitingSenders
        self.clock = clock
        self.buffered = initialBuffer
    }

    func send(_ element: Element) async -> Bool {
        guard !finishing else { return false }
        let elementBytes = byteCount(element)
        let elementMediaCount = mediaCount(element)
        guard elementBytes >= 0,
              elementBytes <= maximumElementBytes,
              elementMediaCount >= 0
        else { return false }
        // Wait for room while the writer is busy; an element too large for the buffer keeps
        // waiting until the writer parks in `next()` (then it goes straight to it) or the mailbox
        // finishes. It is never refused just because an earlier element left the queue.
        while receiver == nil, !fits(elementBytes) {
            guard capacityWaiters.count < maximumWaitingSenders else { return false }
            let resumed = await withCheckedContinuation { continuation in
                capacityWaiters.append(.init(continuation: continuation, elementBytes: elementBytes))
            }
            guard resumed, !finishing else { return false }
        }
        let now = clock.now()
        if let receiver {
            self.receiver = nil
            beginWrite(
                queuedAt: now,
                byteCount: elementBytes,
                mediaCount: elementMediaCount,
                now: now
            )
            receiver.resume(returning: element)
            return true
        }
        if fits(elementBytes) {
            buffered.append(.init(
                element: element,
                enqueuedAtMonotonicNanoseconds: now,
                byteCount: elementBytes,
                mediaCount: elementMediaCount
            ))
            bufferedBytes += elementBytes
            return true
        }
        return false
    }

    func next() async -> Element? {
        precondition(!writerHasInFlightElement, "The screen stream writer must acknowledge each write.")
        if !buffered.isEmpty {
            let bufferedElement = buffered.removeFirst()
            bufferedBytes -= bufferedElement.byteCount
            resumeCapacityWaiter()
            beginWrite(
                queuedAt: bufferedElement.enqueuedAtMonotonicNanoseconds,
                byteCount: bufferedElement.byteCount,
                mediaCount: bufferedElement.mediaCount,
                now: clock.now()
            )
            return bufferedElement.element
        }
        if finishing {
            signalDrainIfNeeded()
            return nil
        }
        return await withCheckedContinuation { continuation in
            precondition(receiver == nil, "The screen stream mailbox supports one writer.")
            receiver = continuation
            resumeCapacityWaiter()
        }
    }

    func didWrite() {
        guard writerHasInFlightElement else {
            precondition(finishing, "The screen stream mailbox has no write in flight.")
            return
        }
        let now = clock.now()
        if let startedAt = inFlightStartedAtMonotonicNanoseconds {
            writeNanoseconds.record(Self.duration(from: startedAt, to: now))
        }
        if inFlightMediaCount > 0 {
            writtenMediaCount = Self.saturatingAdd(
                writtenMediaCount,
                UInt64(clamping: inFlightMediaCount)
            )
            writtenMediaByteCount = Self.saturatingAdd(
                writtenMediaByteCount,
                UInt64(clamping: inFlightByteCount)
            )
        }
        writerHasInFlightElement = false
        inFlightStartedAtMonotonicNanoseconds = nil
        inFlightByteCount = 0
        inFlightMediaCount = 0
        signalDrainIfNeeded()
    }

    func finishAndWait() async {
        beginFinishing()
        guard !buffered.isEmpty || writerHasInFlightElement else {
            signalDrainIfNeeded()
            return
        }
        await withCheckedContinuation { continuation in
            drainWaiters.append(continuation)
        }
    }

    func finish() {
        beginFinishing()
        if buffered.isEmpty {
            signalDrainIfNeeded()
        }
    }

    /// Aborts without draining. This is the only safe terminal when the sole writer failed.
    func abort() {
        guard !finishing
                || !capacityWaiters.isEmpty
                || !buffered.isEmpty
                || writerHasInFlightElement
                || receiver != nil
                || !drainWaiters.isEmpty
        else { return }
        finishing = true
        rejectCapacityWaiters()
        buffered.removeAll(keepingCapacity: true)
        bufferedBytes = 0
        writerHasInFlightElement = false
        inFlightStartedAtMonotonicNanoseconds = nil
        inFlightByteCount = 0
        inFlightMediaCount = 0
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: nil)
        }
        signalDrainIfNeeded()
    }

    func waitUntilDrained() async {
        if finishing, buffered.isEmpty, !writerHasInFlightElement { return }
        await withCheckedContinuation { continuation in
            drainWaiters.append(continuation)
        }
    }

    func setActiveStreamTaskCount(_ count: UInt64) {
        activeStreamTaskCount = count
    }

    func statisticsSnapshot() -> DaemonScreenStreamTransportStatisticsSnapshot {
        .init(
            writtenMediaCount: writtenMediaCount,
            writtenMediaByteCount: writtenMediaByteCount,
            bufferedElementCount: UInt64(buffered.count),
            bufferedByteCount: UInt64(clamping: bufferedBytes),
            writeInFlightCount: writerHasInFlightElement ? 1 : 0,
            pendingSendCount: UInt64(capacityWaiters.count),
            activeStreamTaskCount: activeStreamTaskCount,
            queueNanoseconds: queueNanoseconds.snapshot,
            writeNanoseconds: writeNanoseconds.snapshot
        )
    }

    private func beginFinishing() {
        guard !finishing else { return }
        finishing = true
        rejectCapacityWaiters()
        if buffered.isEmpty, let receiver {
            self.receiver = nil
            receiver.resume(returning: nil)
        }
    }

    private func beginWrite(
        queuedAt: UInt64,
        byteCount: Int,
        mediaCount: Int,
        now: UInt64
    ) {
        writerHasInFlightElement = true
        inFlightStartedAtMonotonicNanoseconds = now
        inFlightByteCount = byteCount
        inFlightMediaCount = mediaCount
        queueNanoseconds.record(Self.duration(from: queuedAt, to: now))
    }

    private func fits(_ elementBytes: Int) -> Bool {
        elementBytes <= maximumBufferedBytes
            && buffered.count < capacity
            && bufferedBytes <= maximumBufferedBytes - elementBytes
    }

    /// The oldest waiting sender that can now proceed retries: the writer is parked in `next()`
    /// (any waiter can hand its element over) or the buffer has room for the waiter's element.
    /// A waiter that still could not proceed is not woken, so there is no busy loop and the
    /// ones behind it are not starved.
    private func resumeCapacityWaiter() {
        let index: Int? = receiver != nil
            ? capacityWaiters.indices.first
            : capacityWaiters.firstIndex { fits($0.elementBytes) }
        guard let index else { return }
        capacityWaiters.remove(at: index).continuation.resume(returning: true)
    }

    private func rejectCapacityWaiters() {
        let waiters = capacityWaiters
        capacityWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: false)
        }
    }

    private func signalDrainIfNeeded() {
        guard finishing, buffered.isEmpty, !writerHasInFlightElement else { return }
        if let receiver {
            self.receiver = nil
            receiver.resume(returning: nil)
        }
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private static func duration(from start: UInt64, to end: UInt64) -> UInt64 {
        end >= start ? end - start : 0
    }

    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let result = lhs.addingReportingOverflow(rhs)
        return result.overflow ? .max : result.partialValue
    }
}
