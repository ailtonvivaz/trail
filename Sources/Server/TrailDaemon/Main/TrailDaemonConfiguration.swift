import Foundation
import TrailInstallation
import TrailLogging

struct TrailDaemonConfiguration: Sendable, Hashable {
    let dataDirectory: URL
    /// The iOS native sources the daemon builds on this Mac (`TrailHooks`).
    let iosSourceDirectory: URL
    /// Trail Microphone as the app ships it, built and signed (`Contents/Library/Audio`). `nil`
    /// outside an app, where the daemon builds the driver from `iosSourceDirectory` instead.
    let microphoneDriverBundle: URL?
    let runnerAndroidSourceDirectory: URL
    /// Where the daemon looks first for a built Android Runner APK (`*.manifest.json` + APK).
    /// See `androidDevelopmentArtifacts`.
    let runnerAndroidDevelopmentArtifactDirectory: URL
    let bindHost: String
    let bindPort: Int
    let managedLaunch: Bool

    static func resolve(
        arguments: [String],
        environment: [String: String],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> TrailDaemonConfiguration {
        guard arguments.isEmpty else {
            throw DaemonInfrastructureError.invalidState("traild_does_not_accept_arguments")
        }

        // Started by a client, the folder comes through TrailProduct.homeEnvironmentKey; started by hand, the daemon
        // picks the same folder its clients would, keyed by its own executable.
        let dataDirectory = TrailDataHome.resolve(
            environment: environment,
            homeDirectory: homeDirectory,
            daemonExecutable: TrailExecutable.current
        )

        let iosSourceDirectory = Self.runnerSources(
            named: "ios",
            override: environment["TRAIL_IOS_SOURCE"],
            preferDevelopmentTree: Self.isDevelopmentBuild
        )
        let runnerAndroidSourceDirectory = Self.runnerSources(
            named: "android",
            override: environment["TRAIL_RUNNER_ANDROID_SOURCE"]
        )

        return TrailDaemonConfiguration(
            dataDirectory: dataDirectory.standardizedFileURL,
            iosSourceDirectory: iosSourceDirectory.standardizedFileURL,
            microphoneDriverBundle: microphoneDriverBundle(override: environment["TRAIL_MICROPHONE_DRIVER"]),
            runnerAndroidSourceDirectory: runnerAndroidSourceDirectory.standardizedFileURL,
            runnerAndroidDevelopmentArtifactDirectory: androidDevelopmentArtifacts(
                sourceDirectory: runnerAndroidSourceDirectory,
                sourceOverride: environment["TRAIL_RUNNER_ANDROID_SOURCE"],
                artifactsOverride: environment["TRAIL_RUNNER_ANDROID_ARTIFACTS"]
            ).standardizedFileURL,
            bindHost: "127.0.0.1",
            bindPort: 0,
            managedLaunch: environment["TRAIL_DAEMON_MANAGED"] == "1"
        )
    }

    /// Where the native sources (iOS hooks, Android Runner) live, in the order they can be trusted.
    ///
    /// Trail builds these on the machine that will run them, from these sources, so a
    /// shipped `traild` has to be able to find them on a Mac that is not the author's. It must
    /// not derive the package root from `#filePath`: the compiler bakes it in, so the binary
    /// inside the DMG would point at a path in the author's worktree and the folder would
    /// never travel with the app.
    ///
    /// Sources rather than a built Runner on purpose: 260 KB of iOS sources serve every Mac,
    /// while a built artifact is 9.4 MB and is good for one Xcode generation — and Trail now
    /// drives whichever Xcode matches the Mac's simulator, so a prebuilt would have to ship one
    /// per generation. The build is cached per source and toolchain, so it is paid once.
    ///
    /// 1. The environment, which always wins: a test or a worktree pointing somewhere else.
    /// 2. `Contents/Resources/runners/<name>` beside the executable — how a shipped app finds
    ///    them, the same way the SwiftPM resource bundles are found.
    /// 3. The package root from `#filePath`, which only resolves in a development build run out
    ///    of `.build`, and is where `swift run --package-path Executables traild` finds them.
    ///
    /// `preferDevelopmentTree` (the iOS sources in a `DEBUG` build) moves (3) before (2) when the
    /// worktree still holds the sources: a Debug Desktop carries a copy taken at its own build, so
    /// a change to `ios` reached the device only after rebuilding the whole app. The iOS hooks
    /// are built from these sources and cached by their content, so the worktree's edit is
    /// what runs next. A shipped app is never `DEBUG` and never reads the author's path.
    static func runnerSources(
        named name: String,
        override: String?,
        preferDevelopmentTree: Bool = false,
        resourcesDirectory: URL? = TrailInstallationLayout.resourcesDirectory(for: TrailExecutable.current),
        packageRoot: URL = Self.developmentPackageRoot,
        directoryExists: (URL) -> Bool = Self.directoryExists
    ) -> URL {
        if let override, !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let development = packageRoot
            .appendingPathComponent(name, isDirectory: true)
        if preferDevelopmentTree, directoryExists(development) {
            debugLog("runner_sources_from_worktree name=\(name) dir=\(development.path)")
            return development.standardizedFileURL
        }
        if let bundled = bundledRunnerSources(
            named: name,
            resourcesDirectory: resourcesDirectory,
            directoryExists: directoryExists
        ) { return bundled }
        return development
    }

    /// The prebuilt Trail Microphone driver: `TRAIL_MICROPHONE_DRIVER` when set, otherwise the copy
    /// in `<app>/Contents/Library/Audio` beside the executable's `Contents/Resources`.
    static func microphoneDriverBundle(
        override: String?,
        resourcesDirectory: URL? = TrailInstallationLayout.resourcesDirectory(for: TrailExecutable.current),
        directoryExists: (URL) -> Bool = Self.directoryExists
    ) -> URL? {
        if let override, !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        }
        guard let resourcesDirectory, resourcesDirectory.lastPathComponent == "Resources" else { return nil }
        let bundled = resourcesDirectory.deletingLastPathComponent()
            .appendingPathComponent("Library/Audio/TrailMicrophone.driver", isDirectory: true)
        return directoryExists(bundled) ? bundled.standardizedFileURL : nil
    }

    /// The Android Runner APK the daemon prefers over the packaged one.
    ///
    /// A Debug Desktop copies the Runner sources and the APK Gradle had packaged into the .app at
    /// build time, and `runnerSources` resolves to that copy. A developer who then rebuilds only
    /// the Runner in the worktree (`./gradlew :app:packageRunnerArtifact`) needs it on the
    /// device: without this, the daemon silently keeps installing the bundled APK, leaving validation on a
    /// stale Runner. Order, first that applies:
    ///
    /// 1. `TRAIL_RUNNER_ANDROID_ARTIFACTS`, always.
    /// 2. In a development build (`developmentBuild`, `DEBUG` only, so a shipped app never reads a
    ///    path baked from the author's machine) whose package root still has a packaged APK, that
    ///    worktree output. It is the one the developer just built, and the sources it is checked
    ///    against for freshness (`AndroidRunnerSourceFreshness`) are the worktree's own, so a
    ///    Kotlin change without a repackage stops with the exact remediation instead of installing
    ///    an older APK. The bundled copy stays the `packaged` fallback behind it.
    /// 3. The `app/build/trail-artifacts` of the resolved sources, as before (the bundled
    ///    `android` has no `build/`, so a shipped app falls through to `Artifacts`).
    ///
    /// `TRAIL_RUNNER_ANDROID_SOURCE` points at one specific tree, so it turns (2) off.
    static func androidDevelopmentArtifacts(
        sourceDirectory: URL,
        sourceOverride: String?,
        artifactsOverride: String?,
        developmentBuild: Bool = Self.isDevelopmentBuild,
        packageRoot: URL = Self.developmentPackageRoot,
        hasPackagedArtifact: (URL) -> Bool = Self.hasPackagedAndroidArtifact
    ) -> URL {
        if let artifactsOverride, !artifactsOverride.isEmpty {
            return URL(fileURLWithPath: artifactsOverride, isDirectory: true)
        }
        if developmentBuild, sourceOverride?.isEmpty != false {
            let worktree = androidArtifactDirectory(in: packageRoot
                .appendingPathComponent("android", isDirectory: true))
            if hasPackagedArtifact(worktree) {
                let bundled = androidArtifactDirectory(in: sourceDirectory)
                if worktree.standardizedFileURL != bundled.standardizedFileURL {
                    debugLog("android_runner_artifacts_from_worktree dir=\(worktree.path)")
                }
                return worktree
            }
            debugLog("android_runner_artifacts_worktree_absent dir=\(worktree.path)")
        }
        return androidArtifactDirectory(in: sourceDirectory)
    }

    /// Where `packageRunnerArtifact` writes, relative to a Gradle project root.
    private static func androidArtifactDirectory(in project: URL) -> URL {
        project
            .appendingPathComponent("app", isDirectory: true)
            .appendingPathComponent("build", isDirectory: true)
            .appendingPathComponent("trail-artifacts", isDirectory: true)
    }

    static func hasPackagedAndroidArtifact(_ directory: URL) -> Bool {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
                .contains { $0.hasSuffix(".manifest.json") }
        } catch {
            return false
        }
    }

    static var isDevelopmentBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    private static func debugLog(_ message: String) {
        TrailLogger(.daemon, "configuration").debug("\(message, privacy: .private)")
    }

    /// `<app>/Contents/Resources/runners/<name>`, when the executable sits in a bundle that
    /// carries them. `nil` when the folder is absent, so a development build falls through.
    private static func bundledRunnerSources(
        named name: String,
        resourcesDirectory: URL?,
        directoryExists: (URL) -> Bool
    ) -> URL? {
        guard let resourcesDirectory else { return nil }
        let candidate = resourcesDirectory
            .appendingPathComponent("runners", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        guard directoryExists(candidate) else { return nil }
        return candidate.standardizedFileURL
    }

    static func directoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// The repository root (the SwiftPM package), baked at compile time. Valid only where this file
    /// still exists, which is the development machine.
    private static let developmentPackageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Main
        .deletingLastPathComponent()  // TrailDaemon
        .deletingLastPathComponent()  // Server
        .deletingLastPathComponent()  // Sources
        .deletingLastPathComponent()  // repository root
}
