import Foundation
import TrailInstallation
import TrailRuntime

public struct IOSSimulatorConfiguration: Sendable, Hashable {
    public let dataDirectory: URL
    public let xcrunPath: String
    /// Bounds one `simctl` listing. Right after a Simulator boots, CoreSimulator answers a
    /// `simctl list` in 10 s or more for a while, so the bound leaves room for that.
    public let discoveryTimeoutNanoseconds: UInt64
    public let bootTimeoutNanoseconds: UInt64
    public let stopTimeoutNanoseconds: UInt64
    /// Safety net of the stop wait, which wakes on device-set changes; not the poll beat.
    public let stopPollIntervalNanoseconds: UInt64
    /// How long a booted guest may lack its display before the adapter restarts it.
    public let displayGraceNanoseconds: UInt64
    public let displayPollIntervalNanoseconds: UInt64

    public init(
        dataDirectory: URL,
        xcrunPath: String = "/usr/bin/xcrun",
        discoveryTimeoutNanoseconds: UInt64 = 30_000_000_000,
        bootTimeoutNanoseconds: UInt64 = 120_000_000_000,
        stopTimeoutNanoseconds: UInt64 = 30_000_000_000,
        stopPollIntervalNanoseconds: UInt64 = 1_000_000_000,
        displayGraceNanoseconds: UInt64 = 3_000_000_000,
        displayPollIntervalNanoseconds: UInt64 = 250_000_000
    ) {
        self.dataDirectory = dataDirectory.standardizedFileURL
        self.xcrunPath = xcrunPath
        self.discoveryTimeoutNanoseconds = discoveryTimeoutNanoseconds
        self.bootTimeoutNanoseconds = bootTimeoutNanoseconds
        self.stopTimeoutNanoseconds = stopTimeoutNanoseconds
        self.stopPollIntervalNanoseconds = stopPollIntervalNanoseconds
        self.displayGraceNanoseconds = displayGraceNanoseconds
        self.displayPollIntervalNanoseconds = displayPollIntervalNanoseconds
    }

    public static func developmentDefault(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> IOSSimulatorConfiguration {
        let dataDirectory = TrailDataHome.resolve(
            environment: environment,
            homeDirectory: homeDirectory,
            daemonExecutable: Bundle.main.executableURL
        )

        return IOSSimulatorConfiguration(dataDirectory: dataDirectory)
    }

    var sessionDirectory: URL {
        TrailPaths(dataHome: dataDirectory).sessions
    }
}
