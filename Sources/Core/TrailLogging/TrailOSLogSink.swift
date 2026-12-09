#if canImport(OSLog)
import OSLog
import Synchronization

/// Sends Trail's log lines to the unified log, under Trail's one subsystem.
///
/// This is the only place in Trail that names `OSLog`. Everything else logs through `TrailLogger`,
/// which is why a line reaches the log file and the unified log with the same text.
public final class TrailOSLogSink: TrailLogSink {
    private let loggers = Mutex<[String: Logger]>([:])

    public init() {}

    public func write(_ entry: TrailLogEntry) {
        let logger = loggers.withLock { cache in
            if let cached = cache[entry.category] { return cached }
            let created = Logger(subsystem: TrailLog.subsystem, category: entry.category)
            cache[entry.category] = created
            return created
        }
        // The message is already built and already redacted by TrailLogMessage, so it is public
        // here by construction: TRAIL_LOG_PRIVATE decided that, not the unified log.
        let message = entry.message
        switch entry.level {
        case .debug: logger.debug("\(message, privacy: .public)")
        case .info: logger.info("\(message, privacy: .public)")
        case .notice: logger.notice("\(message, privacy: .public)")
        case .warning: logger.warning("\(message, privacy: .public)")
        case .error: logger.error("\(message, privacy: .public)")
        case .fault: logger.fault("\(message, privacy: .public)")
        }
    }
}
#endif

public extension TrailLog {
    /// The host's own log: the unified log where there is one, standard error elsewhere.
    static func platformSink() -> any TrailLogSink {
        #if canImport(OSLog)
        TrailOSLogSink()
        #else
        TrailStandardErrorLogSink()
        #endif
    }
}
