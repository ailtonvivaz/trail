import Foundation
import Testing
import TrailInstallation

struct DaemonCoexistenceTests {
    private static func side(
        _ version: String? = "1.2.0",
        major: UInt16 = 1,
        minor: UInt16 = 3,
        identity: String = "installed",
        executable: String? = "/installed/traild"
    ) -> DaemonCoexistence.Side {
        .init(
            productVersion: version.map(TrailProductVersion.init),
            protocolMajor: major,
            protocolMinor: minor,
            buildIdentity: identity,
            executable: executable
        )
    }

    @Test func rulesInOrder() {
        let client = Self.side(identity: "client")
        let cases: [(DaemonCoexistence.Side, Bool, Bool, DaemonCoexistence.Verdict)] = [
            (Self.side(identity: "client"), true, true, .use),
            (Self.side("2.0.0"), true, true, .replace(.developmentBuild)),
            (Self.side(major: 2, identity: "client"), false, false, .use),
            (Self.side(major: 2), false, false, .replace(.orphan)),
            (Self.side(major: 0), false, true, .replace(.upgrade)),
            (Self.side(major: 2), false, true, .blockedByNewer),
            (Self.side(nil, executable: nil), false, true, .replace(.upgrade)),
            (Self.side("1.1.0", minor: 9), false, true, .replace(.upgrade)),
            (Self.side("1.3.0"), false, true, .useWithNotice(.newerDaemon)),
            (Self.side("1.3.0", minor: 2), false, true, .blockedByNewer),
            (Self.side(minor: 4), false, true, .blockedByNewer),
            (Self.side(), false, true, .useWithNotice(.sameVersionOtherBuild)),
        ]
        for (daemon, development, exists, expected) in cases {
            #expect(DaemonCoexistence.verdict(
                client: client, daemon: daemon, development: development,
                executableOnDisk: { _ in exists ? .present(identity: daemon.buildIdentity) : .missing }
            ) == expected)
        }
    }

    /// A DMG installed over a running Trail: same path, same version, new binary. The daemon still
    /// runs the old build and is replaced instead of reused with a notice.
    @Test func daemonWhoseExecutableWasReplacedOnDiskIsReplaced() {
        let client = Self.side(identity: "new")
        let daemon = Self.side(identity: "old")
        let replaced = DaemonCoexistence.verdict(
            client: client, daemon: daemon, development: false,
            executableOnDisk: { _ in .present(identity: "new") }
        )
        #expect(replaced == .replace(.replacedOnDisk))
        // A newer daemon is replaced too when its own binary is gone from disk under it.
        let newer = Self.side("1.3.0", identity: "old")
        #expect(DaemonCoexistence.verdict(
            client: client, daemon: newer, development: false,
            executableOnDisk: { _ in .present(identity: "other") }
        ) == .replace(.replacedOnDisk))
        // Unreadable identity keeps the version rules.
        #expect(DaemonCoexistence.verdict(
            client: client, daemon: daemon, development: false,
            executableOnDisk: { _ in .present(identity: nil) }
        ) == .useWithNotice(.sameVersionOtherBuild))
    }

    @Test func installedReleasesDoNotReplaceOneAnother() {
        let releases = ["1.1.0", "1.2.0", "1.3.0"].flatMap { version in
            [UInt16(1), 2].flatMap { major in
                [UInt16(2), 3].flatMap { minor in
                    ["a", "b"].map { Self.side(version, major: major, minor: minor, identity: $0) }
                }
            }
        }
        for client in releases {
            for daemon in releases {
                let forward = DaemonCoexistence.verdict(
                    client: client, daemon: daemon, development: false, executableOnDisk: { _ in .present(identity: daemon.buildIdentity) }
                )
                let reverse = DaemonCoexistence.verdict(
                    client: daemon, daemon: client, development: false, executableOnDisk: { _ in .present(identity: client.buildIdentity) }
                )
                if case .replace = forward, case .replace = reverse {
                    Issue.record("Two installed releases would both replace one another.")
                }
            }
        }
    }

    @Test func channelUsesInstalledLayout() {
        let formula = TrailProduct.formulaName
        let paths: [(String, TrailInstallationChannel)] = [
            ("/opt/homebrew/Cellar/\(formula)/1.2.0/libexec/traild", .homebrew),
            ("/opt/homebrew/Caskroom/\(formula)/1.2.0/Trail.app/Contents/MacOS/traild", .homebrew),
            ("/Applications/Trail.app/Contents/MacOS/traild", .app),
            ("/opt/trail/libexec/traild", .standalone),
        ]
        for (path, expected) in paths {
            #expect(TrailInstallationChannel.detect(executable: URL(fileURLWithPath: path)) == expected)
        }
        let cask = URL(fileURLWithPath: paths[1].0)
        #expect(TrailInstallationChannel.homebrew.updateInstruction(executable: cask) == "brew upgrade --cask \(formula)")
    }
}
