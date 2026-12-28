import Foundation

public enum DaemonCoexistence {
    public struct Side: Sendable {
        public let productVersion: TrailProductVersion?
        public let protocolMajor: UInt16
        public let protocolMinor: UInt16
        public let buildIdentity: String?
        public let executable: String?

        public init(
            productVersion: TrailProductVersion?,
            protocolMajor: UInt16,
            protocolMinor: UInt16,
            buildIdentity: String?,
            executable: String?
        ) {
            self.productVersion = productVersion
            self.protocolMajor = protocolMajor
            self.protocolMinor = protocolMinor
            self.buildIdentity = buildIdentity
            self.executable = executable
        }
    }

    public enum Notice: String, Sendable, Codable {
        case newerDaemon = "newer_daemon"
        case sameVersionOtherBuild = "same_version_other_build"
        case daemonBusy = "daemon_busy"

        /// The English text every surface (CLI warning, MCP `_meta`) shows for this notice.
        public var message: String {
            switch self {
            case .newerDaemon:
                "A newer Trail daemon is running, and this Trail is using it. Update this Trail to match."
            case .sameVersionOtherBuild:
                "A Trail daemon of the same version from another build is running, and this Trail is using it."
            case .daemonBusy:
                "The running Trail daemon is busy. Trail will keep using it and try to switch on the next connection."
            }
        }
    }

    public enum Replacement: Sendable, Equatable {
        case developmentBuild
        case orphan
        /// The daemon's executable was replaced on disk (the app or package was updated in place):
        /// the running daemon is an older build of that install, whatever its version says.
        case replacedOnDisk
        case upgrade
    }

    /// What sits at the running daemon's executable path now.
    public enum ExecutableOnDisk: Sendable, Equatable {
        case missing
        /// The file's build identity, `nil` when it cannot be read.
        case present(identity: String?)

        /// Reads the file at `path` with the same identity the daemon registered for itself.
        public static func at(_ path: String) -> ExecutableOnDisk {
            guard FileManager.default.fileExists(atPath: path) else { return .missing }
            return .present(identity: TrailBuildIdentity.of(executableAt: URL(fileURLWithPath: path)))
        }
    }

    public enum Verdict: Sendable, Equatable {
        case use
        case useWithNotice(Notice)
        case replace(Replacement)
        case blockedByNewer
    }

    public static func verdict(
        client: Side,
        daemon: Side,
        development: Bool,
        executableOnDisk: (String) -> ExecutableOnDisk
    ) -> Verdict {
        let sameBuild = client.buildIdentity.map { $0 == daemon.buildIdentity } ?? false
        if development { return sameBuild ? .use : .replace(.developmentBuild) }
        if sameBuild { return .use }
        if let executable = daemon.executable {
            switch executableOnDisk(executable) {
            case .missing:
                return .replace(.orphan)
            case let .present(identity?) where daemon.buildIdentity.map({ $0 != identity }) ?? false:
                // Installing a new DMG over a running Trail keeps the old daemon alive at the same
                // path and, with the same version, it was reused with a notice (rc.14 → rc.15).
                return .replace(.replacedOnDisk)
            case .present:
                break
            }
        }
        if daemon.protocolMajor != client.protocolMajor {
            return daemon.protocolMajor < client.protocolMajor ? .replace(.upgrade) : .blockedByNewer
        }
        guard let daemonVersion = daemon.productVersion else { return .replace(.upgrade) }
        let clientVersion = client.productVersion ?? TrailProductVersion("")
        let daemonOrder = (daemonVersion, daemon.protocolMinor)
        let clientOrder = (clientVersion, client.protocolMinor)
        if daemonOrder < clientOrder { return .replace(.upgrade) }
        if daemonOrder == clientOrder { return .useWithNotice(.sameVersionOtherBuild) }
        return daemon.protocolMinor == client.protocolMinor ? .useWithNotice(.newerDaemon) : .blockedByNewer
    }
}
