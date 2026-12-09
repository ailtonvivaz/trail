import Foundation
import Synchronization
import TrailIOSDevice
import TrailTools

/// What Trail has seen of one physical iPhone's log during one Session generation: the backfill of a device's
/// log is this ring, never the device's archive (`CreateArchive` takes 33-36 s and ~320 MB).
///
/// It is fed by an open follow and by the passive companion of the application under test
/// (`IOSDeviceLogCompanion`), bounded by lines and bytes (the oldest line goes first), and it knows where its
/// coverage starts, so a read says what it could not see instead of looking complete.
///
/// All times are the host's clock (the moment Trail received the batch): the device's clock may differ, and a
/// lookback is the host's "N seconds ago".
final class IOSDeviceLogRing: Sendable {
    /// One entry the device sent, mapped; `pid` is the process that wrote it and `processPath` is its executable path.
    struct Item: Sendable {
        let pid: UInt32
        let processPath: String?
        let entry: LogEntry

        init(pid: UInt32, processPath: String? = nil, entry: LogEntry) {
            self.pid = pid
            self.processPath = processPath
            self.entry = entry
        }
    }

    /// An open source of lines. `pid` nil is the whole device.
    struct Feed: Hashable, Sendable {
        fileprivate let id: UInt64
        let pid: UInt32?
    }

    /// What a read of the ring found.
    struct Read: Sendable {
        /// Oldest first, at most the requested limit.
        let entries: [LogEntry]
        /// Entries of the scope inside the lookback that the requested limit left out.
        let limitedCount: Int
        /// Lines the ring saw but could not keep because they break the public bounds.
        let rejectedCount: Int
        /// Entries left out because the response's raw-byte bound ended first.
        let byteLimitedCount: Int
        /// The start of the stretch Trail has been seeing this scope without a gap, up to the read.
        let coverageStart: Date
        /// The host's clock at the read.
        let readAt: Date
    }

    private struct Stored {
        let receivedAt: Date
        let pid: UInt32
        let processPath: String?
        /// nil: the line broke the public bounds and was not kept (it still counts as dropped).
        let entry: LogEntry?
        let bytes: Int
    }

    private struct State {
        var stored: [Stored] = []
        var head = 0
        var bytes = 0
        var evictedThrough: Date?
        var nextFeedID: UInt64 = 0
        var feeds: [UInt64: (pid: UInt32?, since: Date)] = [:]
        var recentOrder: [(at: Date, key: Int)] = []
        var recentHead = 0
        var recentKeys: Set<Int> = []
    }

    /// The same line arriving from two feeds (the companion and a follow of the same process) is kept once, within
    /// this window.
    static let duplicateWindow: TimeInterval = 10
    /// Fixed cost per line on top of its text, so a million empty lines still cost memory.
    static let lineOverheadBytes = 128

    private let maximumLines: Int
    private let maximumBytes: Int
    private let now: @Sendable () -> Date
    private let state = Mutex(State())

    init(maximumLines: Int, maximumBytes: Int, now: @escaping @Sendable () -> Date) {
        self.maximumLines = max(1, maximumLines)
        self.maximumBytes = max(1, maximumBytes)
        self.now = now
    }

    // MARK: Feeds

    /// Starts counting `pid` (nil: the whole device) as seen from now on. End it with `end(_:)`.
    func begin(pid: UInt32?) -> Feed {
        let at = now()
        return state.withLock { state in
            state.nextFeedID &+= 1
            let id = state.nextFeedID
            state.feeds[id] = (pid, at)
            return Feed(id: id, pid: pid)
        }
    }

    func end(_ feed: Feed) {
        state.withLock { _ = $0.feeds.removeValue(forKey: feed.id) }
    }

    // MARK: Writing

    /// Maps and keeps a batch of the device's log channel.
    func append(batch: IOSDeviceLogBatch) {
        append(batch.entries.map {
            Item(pid: $0.pid, processPath: $0.processPath, entry: IOSDeviceLogRecordMapper.entry(from: $0))
        })
    }

    func append(_ items: [Item]) {
        guard !items.isEmpty else { return }
        let at = now()
        state.withLock { state in
            Self.pruneRecent(&state, at: at)
            for item in items {
                let key = item.entry.raw.hashValue
                guard state.recentKeys.insert(key).inserted else { continue }
                state.recentOrder.append((at, key))
                let fits = Self.fitsPublicBounds(item.entry)
                let bytes = fits
                    ? item.entry.raw.utf8.count + item.entry.message.utf8.count + Self.lineOverheadBytes
                    : Self.lineOverheadBytes
                state.stored.append(Stored(
                    receivedAt: at,
                    pid: item.pid,
                    processPath: item.processPath,
                    entry: fits ? item.entry : nil,
                    bytes: bytes
                ))
                state.bytes += bytes
            }
            evict(&state)
        }
    }

    private func evict(_ state: inout State) {
        while state.stored.count - state.head > maximumLines
            || (state.bytes > maximumBytes && state.stored.count - state.head > 1)
        {
            let oldest = state.stored[state.head]
            state.bytes -= oldest.bytes
            state.evictedThrough = oldest.receivedAt
            state.head += 1
        }
        // Compacts once the dead prefix outweighs the live part, so eviction stays amortized O(1).
        if state.head > 4_096, state.head * 2 > state.stored.count {
            state.stored.removeFirst(state.head)
            state.head = 0
        }
    }

    private static func pruneRecent(_ state: inout State, at: Date) {
        let cutoff = at.addingTimeInterval(-duplicateWindow)
        while state.recentHead < state.recentOrder.count, state.recentOrder[state.recentHead].at < cutoff {
            state.recentKeys.remove(state.recentOrder[state.recentHead].key)
            state.recentHead += 1
        }
        if state.recentHead > 4_096, state.recentHead * 2 > state.recentOrder.count {
            state.recentOrder.removeFirst(state.recentHead)
            state.recentHead = 0
        }
    }

    /// Whether an entry stays inside the limits every backfill response promises (`LogBackfillLimits`): a line past
    /// them is dropped here, once, and counted, instead of failing a later read as a whole.
    static func fitsPublicBounds(_ entry: LogEntry) -> Bool {
        func fits(_ text: String?, _ maximum: Int) -> Bool {
            (text?.lengthOfBytes(using: .utf8) ?? 0) <= maximum
        }
        return !entry.raw.isEmpty
            && fits(entry.raw, LogBackfillLimits.maximumRawLineBytes)
            && fits(entry.message, LogBackfillLimits.maximumMessageBytes)
            && fits(entry.sourceTimestamp, LogBackfillLimits.maximumSourceTimestampBytes)
            && fits(entry.sourceLevel, LogBackfillLimits.maximumSourceLevelBytes)
            && fits(entry.tag, LogBackfillLimits.maximumTagBytes)
            && fits(entry.process, LogBackfillLimits.maximumProcessBytes)
            && fits(entry.subsystem, LogBackfillLimits.maximumSubsystemBytes)
            && fits(entry.category, LogBackfillLimits.maximumCategoryBytes)
    }

    // MARK: Reading

    /// The newest `limit` entries of `processID` (nil: the whole device unless `bundlePath` is given) received since
    /// `since`, oldest first, and where the ring's coverage of that scope starts.
    ///
    /// When `bundlePath` is set, entries whose `processPath` is the main executable inside that `.app` bundle also
    /// match, so a backfill still returns what Trail saw of an application after its process exited or restarted.
    func read(since: Date, processID: UInt32?, bundlePath: String? = nil, limit: Int) -> Read {
        let at = now()
        return state.withLock { state in
            var matched: [LogEntry] = []
            var rejected = 0
            for index in state.head ..< state.stored.count {
                let stored = state.stored[index]
                guard stored.receivedAt >= since else { continue }
                guard Self.matchesScope(stored, processID: processID, bundlePath: bundlePath) else { continue }
                if let entry = stored.entry {
                    matched.append(entry)
                } else {
                    rejected += 1
                }
            }
            var kept: [LogEntry] = []
            var rawBytes = 0
            var byteLimited = 0
            // Newest first, so the raw-byte bound of the response cuts the oldest.
            for entry in matched.suffix(limit).reversed() {
                let raw = entry.raw.lengthOfBytes(using: .utf8)
                if rawBytes <= LogBackfillLimits.maximumAggregateRawBytes - raw {
                    rawBytes += raw
                    kept.append(entry)
                } else {
                    byteLimited += 1
                }
            }
            return Read(
                entries: kept.reversed(),
                limitedCount: max(0, matched.count - limit),
                rejectedCount: rejected,
                byteLimitedCount: byteLimited,
                coverageStart: Self.coverageStart(state, processID: processID, at: at),
                readAt: at
            )
        }
    }

    private static func matchesScope(_ stored: Stored, processID: UInt32?, bundlePath: String?) -> Bool {
        guard processID != nil || bundlePath != nil else { return true }
        if let processID, stored.pid == processID { return true }
        if let bundlePath {
            return IOSDeviceApplicationProcessResolver.isMainExecutable(stored.processPath, inBundleAt: bundlePath)
        }
        return false
    }

    /// The oldest instant from which the scope has been fed without a gap, up to `at`. Nothing feeding it now means
    /// Trail sees nothing now: `at`.
    private static func coverageStart(_ state: State, processID: UInt32?, at: Date) -> Date {
        let covering = state.feeds.values.filter { feed in
            feed.pid == nil || (processID != nil && feed.pid == processID)
        }
        guard let first = covering.map({ $0.since }).min() else { return at }
        if let evicted = state.evictedThrough { return max(first, evicted) }
        return first
    }
}

extension IOSDeviceLogRing {
    /// The ring of the generation `connection` belongs to, created on first use with the policy's bounds. The
    /// connection owns it (`IOSDeviceGenerationAttachments`): a new generation starts with an empty ring and nothing
    /// outlives the connection, so there is no registry to clean.
    static func of(
        _ connection: any IOSDeviceLogsConnection,
        policy: IOSDeviceToolsPolicy,
        now: @escaping @Sendable () -> Date
    ) -> IOSDeviceLogRing {
        connection.attachments.value(IOSDeviceLogRing.self) {
            IOSDeviceLogRing(
                maximumLines: policy.logRingMaximumLines,
                maximumBytes: policy.logRingMaximumBytes,
                now: now
            )
        }
    }
}
