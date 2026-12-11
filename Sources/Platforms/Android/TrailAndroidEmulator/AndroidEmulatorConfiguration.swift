import Foundation
import TrailAndroidShared
import TrailInstallation

public struct AndroidEmulatorConfiguration: Sendable, Hashable {
    public let dataDirectory: URL
    public let developmentArtifactDirectory: URL
    public let packagedArtifactDirectory: URL
    public let guestPort: UInt16
    public let bootTimeoutNanoseconds: UInt64
    public let bootPollIntervalNanoseconds: UInt64
    /// How long a start or restart waits, after boot completes, for the launcher to be in front
    /// (capped by the boot deadline). A guest that never shows it (a setup wizard, a lock screen
    /// over another activity) is returned as booted once this runs out.
    public let launcherSettleTimeoutNanoseconds: UInt64
    public let stopTimeoutNanoseconds: UInt64
    public let stopPollIntervalNanoseconds: UInt64
    /// How often a Session on a locked device reads whether its user unlocked it.
    public let unlockPollIntervalNanoseconds: UInt64
    /// Safety net of a start or restart that waits for adb's device list to change: the wait ends on
    /// the tracker's signal, or after this long when no signal came (tracker down, or a change adb
    /// does not announce), and the list is read again.
    public let deviceChangeSafetyIntervalNanoseconds: UInt64

    public init(
        dataDirectory: URL,
        developmentArtifactDirectory: URL,
        packagedArtifactDirectory: URL,
        guestPort: UInt16 = 38_173,
        bootTimeoutNanoseconds: UInt64 = 180_000_000_000,
        bootPollIntervalNanoseconds: UInt64 = 500_000_000,
        launcherSettleTimeoutNanoseconds: UInt64 = 20_000_000_000,
        stopTimeoutNanoseconds: UInt64 = 30_000_000_000,
        stopPollIntervalNanoseconds: UInt64 = 250_000_000,
        unlockPollIntervalNanoseconds: UInt64 = 1_000_000_000,
        deviceChangeSafetyIntervalNanoseconds: UInt64 = 2_000_000_000
    ) {
        self.dataDirectory = dataDirectory.standardizedFileURL
        self.developmentArtifactDirectory = developmentArtifactDirectory.standardizedFileURL
        self.packagedArtifactDirectory = packagedArtifactDirectory.standardizedFileURL
        self.guestPort = guestPort
        self.bootTimeoutNanoseconds = bootTimeoutNanoseconds
        self.bootPollIntervalNanoseconds = bootPollIntervalNanoseconds
        self.launcherSettleTimeoutNanoseconds = launcherSettleTimeoutNanoseconds
        self.stopTimeoutNanoseconds = stopTimeoutNanoseconds
        self.stopPollIntervalNanoseconds = stopPollIntervalNanoseconds
        self.unlockPollIntervalNanoseconds = unlockPollIntervalNanoseconds
        self.deviceChangeSafetyIntervalNanoseconds = deviceChangeSafetyIntervalNanoseconds
    }

    public static func developmentDefault(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Self {
        let dataDirectory = TrailDataHome.resolve(
            environment: environment,
            homeDirectory: homeDirectory,
            daemonExecutable: Bundle.main.executableURL
        )

        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let runnerRoot = packageRoot
            .appendingPathComponent("android", isDirectory: true)
        let developmentArtifactDirectory: URL
        if let override = environment["TRAIL_RUNNER_ANDROID_ARTIFACTS"], !override.isEmpty {
            developmentArtifactDirectory = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            developmentArtifactDirectory = runnerRoot
                .appendingPathComponent("app", isDirectory: true)
                .appendingPathComponent("build", isDirectory: true)
                .appendingPathComponent("trail-artifacts", isDirectory: true)
        }

        return Self(
            dataDirectory: dataDirectory,
            developmentArtifactDirectory: developmentArtifactDirectory,
            packagedArtifactDirectory: runnerRoot
                .appendingPathComponent("Artifacts", isDirectory: true)
        )
    }

    var artifactCacheDirectory: URL {
        TrailPaths(dataHome: dataDirectory).cache
            .appendingPathComponent("android-runner", isDirectory: true)
    }

    /// Where the screen stream keeps the file the Emulator writes frames into
    /// (`AndroidEmulatorFramesDirectory`: Trail's cache on the Mac, the user's runtime directory on Linux).
    var emulatorFramesDirectory: URL {
        AndroidEmulatorFramesDirectory.resolve(
            dataDirectory: dataDirectory,
            cacheDirectory: TrailPaths(dataHome: dataDirectory).cache
        )
    }

    /// The Gradle project behind the development artifact, when it sits where
    /// `packageRunnerArtifact` writes it (`<project>/app/build/trail-artifacts`). An artifact
    /// pointed at from elsewhere has no known sources and is not checked for freshness.
    var developmentSourceProject: URL? {
        let artifacts = developmentArtifactDirectory.standardizedFileURL
        let build = artifacts.deletingLastPathComponent()
        let app = build.deletingLastPathComponent()
        guard artifacts.lastPathComponent == "trail-artifacts",
              build.lastPathComponent == "build",
              app.lastPathComponent == "app"
        else { return nil }
        return app.deletingLastPathComponent()
    }

    /// Where the Runner APK comes from; physical devices install the same one.
    public var artifactInputs: AndroidRunnerArtifactInputs {
        AndroidRunnerArtifactInputs(
            cacheDirectory: artifactCacheDirectory,
            sources: [
                AndroidRunnerArtifactSource(
                    rootDirectory: developmentArtifactDirectory,
                    kind: .explicitDevelopment,
                    sourceProject: developmentSourceProject
                ),
                AndroidRunnerArtifactSource(
                    rootDirectory: packagedArtifactDirectory,
                    kind: .packaged
                ),
            ]
        )
    }
}
