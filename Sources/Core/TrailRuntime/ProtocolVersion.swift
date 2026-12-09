/// Version of a Trail protocol boundary.
///
/// Both peers exchange the complete value and speak only the same one: there is no range of
/// compatible versions. A Trail that meets a daemon of another protocol replaces it or stops
/// (`DaemonCoexistence`).
public struct ProtocolVersion: Codable, Sendable, Hashable, Comparable {
    public let major: UInt16
    public let minor: UInt16

    public init(major: UInt16, minor: UInt16) {
        self.major = major
        self.minor = minor
    }

    public static let current = ProtocolVersion(major: 0, minor: 1)

    public static func < (lhs: ProtocolVersion, rhs: ProtocolVersion) -> Bool {
        (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
    }
}
