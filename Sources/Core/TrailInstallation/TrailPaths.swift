import Foundation

/// The product data roots for an installation.
public struct TrailPaths: Sendable, Hashable {
    public let dataHome: URL

    public init(dataHome: URL) {
        self.dataHome = dataHome
    }

    public var cache: URL { dataHome.appendingPathComponent("cache", isDirectory: true) }
    public var logs: URL { dataHome.appendingPathComponent("logs", isDirectory: true) }
    public var runtime: URL { dataHome.appendingPathComponent("runtime", isDirectory: true) }
    public var captures: URL { dataHome.appendingPathComponent("captures", isDirectory: true) }
    public var networkTraffic: URL { dataHome.appendingPathComponent("network-traffic", isDirectory: true) }
    public var certificateAuthority: URL { dataHome.appendingPathComponent("ca", isDirectory: true) }
    public var sessions: URL { dataHome.appendingPathComponent("sessions", isDirectory: true) }
    public var diagnostics: URL { dataHome.appendingPathComponent("diagnostics", isDirectory: true) }
}
