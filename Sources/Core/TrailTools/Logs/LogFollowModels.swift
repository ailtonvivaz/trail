import Foundation
import TrailRuntime

public enum LogFollowLimits {
    public static let maximumApplicationIDBytes = LogBackfillLimits.maximumApplicationIDBytes
    public static let maximumBufferedEvents = 256
}

public struct LogFollowRequest: Codable, Hashable, Sendable {
    public let scope: LogBackfillScope
    public let applicationID: String?
    /// Only entries from this source; nil follows every source the app has.
    public let source: LogSource?

    public init(scope: LogBackfillScope, applicationID: String? = nil, source: LogSource? = nil) throws {
        // Reuse the canonical scope/application validation owned by Logs without creating a
        // second bundle-ID grammar. The finite-only bounds are fixed valid sentinels here.
        let validated = try LogBackfillRequest(
            scope: scope,
            applicationID: applicationID,
            limit: 1,
            lookbackSeconds: 1,
            source: source
        )
        self.scope = validated.scope
        self.applicationID = validated.applicationID
        self.source = validated.source
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            scope: container.decode(LogBackfillScope.self, forKey: .scope),
            applicationID: container.decodeIfPresent(String.self, forKey: .applicationID),
            source: container.decodeIfPresent(LogSource.self, forKey: .source)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case scope
        case applicationID = "applicationId"
        case source
    }
}

public enum LogFollowDropReason: String, Codable, Hashable, Sendable {
    case bufferOverflow = "buffer_overflow"
    case malformedSourceLine = "malformed_source_line"
    case oversizedSourceLine = "oversized_source_line"
}

public struct LogFollowDrop: Codable, Hashable, Sendable {
    public let count: Int
    public let reason: LogFollowDropReason

    public init(count: Int, reason: LogFollowDropReason) throws {
        guard count > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "A log follow drop count must be positive.",
                details: [.init(key: "field", value: "count")]
            )
        }
        self.count = count
        self.reason = reason
    }
}

public enum LogFollowProviderEvent: Hashable, Sendable {
    case entry(LogEntry)
    case dropped(LogFollowDrop)
}

/// One native forward-only log producer. Closing is idempotent at the provider boundary.
public final class LogFollowProviderSubscription: Sendable {
    public let events: AsyncThrowingStream<LogFollowProviderEvent, any Error>
    private let closeOperation: @Sendable () async -> Void

    public init(
        events: AsyncThrowingStream<LogFollowProviderEvent, any Error>,
        close: @escaping @Sendable () async -> Void
    ) {
        self.events = events
        self.closeOperation = close
    }

    public func close() async {
        await closeOperation()
    }
}
