public enum LogFollowDropReason: String, Codable, Hashable, Sendable {
    case bufferOverflow = "buffer_overflow"
    case malformedSourceLine = "malformed_source_line"
    case oversizedSourceLine = "oversized_source_line"
}

public struct LogFollowOpened: Codable, Hashable, Sendable {
    public let session: SessionSnapshot
    public let scope: LogBackfillScope
    public let applicationID: String?

    public init(
        session: SessionSnapshot,
        scope: LogBackfillScope,
        applicationID: String?
    ) {
        self.session = session
        self.scope = scope
        self.applicationID = applicationID
    }

    private enum CodingKeys: String, CodingKey {
        case session, scope
        case applicationID = "applicationId"
    }
}

public enum LogFollowEvent: Hashable, Sendable {
    case entry(sequence: UInt64, entry: LogEntry)
    case dropped(sequence: UInt64, count: Int, reason: LogFollowDropReason)
    case closed(sequence: UInt64, reason: String)
}

