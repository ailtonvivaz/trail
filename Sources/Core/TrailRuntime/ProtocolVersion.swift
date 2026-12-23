/// Version of a Trail protocol boundary.
///
/// On one Mac, client and daemon speak only the same version: a Trail that meets a daemon of another
/// protocol replaces it or stops (`DaemonCoexistence`). Trail Remote updates on its own schedule, so the
/// remote listener speaks every version from `minimum` to `current`, whichever the app asks for.
public struct ProtocolVersion: Codable, Sendable, Hashable, Comparable {
    public let major: UInt16
    public let minor: UInt16

    public init(major: UInt16, minor: UInt16) {
        self.major = major
        self.minor = minor
    }

    public static let current = ProtocolVersion(major: 0, minor: 6)

    /// The oldest version the remote listener still speaks. It goes up only with a change that breaks
    /// what Trail Remote reaches; a change that only adds leaves it alone.
    public static let minimum = ProtocolVersion(major: 0, minor: 5)

    public static func < (lhs: ProtocolVersion, rhs: ProtocolVersion) -> Bool {
        (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
    }
}
