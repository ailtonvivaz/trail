import Foundation
import Testing

@testable import TrailDaemon

/// Where a shipped `traild` looks for the Runner sources it compiles on the user's machine.
///
/// This used to come from `#filePath` alone, baked at compile time, so the binary inside the DMG
/// pointed at a path in the author's worktree and the sources never travelled with the app. The
/// Runner is lazy, so the DMG looked fine until something needed one.
@Suite("Runner sources inside a shipped app")
struct TrailDaemonRunnerSourcesTests {
    private static let resources = URL(fileURLWithPath: "/Applications/Trail.app/Contents/Resources")

    @Test("The environment wins over everything, for tests and worktrees")
    func overrideWins() {
        let resolved = TrailDaemonConfiguration.runnerSources(
            named: "ios",
            override: "/somewhere/else",
            resourcesDirectory: Self.resources,
            directoryExists: { _ in true }
        )
        #expect(resolved.path == "/somewhere/else")
    }

    @Test("A shipped app takes the sources it carries, not the author's worktree")
    func prefersTheBundledCopy() {
        let resolved = TrailDaemonConfiguration.runnerSources(
            named: "ios",
            override: nil,
            resourcesDirectory: Self.resources,
            directoryExists: { $0.path.hasPrefix("/Applications/Trail.app/") }
        )
        #expect(resolved.path == "/Applications/Trail.app/Contents/Resources/runners/ios")
    }

    @Test("Each platform resolves to its own folder")
    func resolvesPerPlatform() {
        let resolved = TrailDaemonConfiguration.runnerSources(
            named: "android",
            override: nil,
            resourcesDirectory: Self.resources,
            directoryExists: { _ in true }
        )
        #expect(resolved.path.hasSuffix("/Contents/Resources/runners/android"))
    }

    /// `swift run traild` out of `.build`: no bundle carries anything, and the package root from
    /// `#filePath` is the only thing that can answer.
    @Test("A development build falls back to the package root")
    func fallsBackToThePackageRoot() {
        let resolved = TrailDaemonConfiguration.runnerSources(
            named: "ios",
            override: nil,
            resourcesDirectory: Self.resources,
            directoryExists: { _ in false }
        )
        #expect(resolved.path.hasSuffix("/ios"))
        #expect(!resolved.path.hasPrefix("/Applications/Trail.app"))
    }

    @Test("A Debug Desktop takes the worktree's iOS Runner sources over the copy taken at its build")
    func debugPrefersTheWorktreeIOSSources() {
        let worktree = URL(fileURLWithPath: "/work/trail")
        let resolved = TrailDaemonConfiguration.runnerSources(
            named: "ios",
            override: nil,
            preferDevelopmentTree: true,
            resourcesDirectory: Self.resources,
            packageRoot: worktree,
            directoryExists: { _ in true }
        )
        #expect(resolved.path == "/work/trail/ios")
        // A worktree without the sources (moved, deleted) falls back to the bundled copy.
        let gone = TrailDaemonConfiguration.runnerSources(
            named: "ios",
            override: nil,
            preferDevelopmentTree: true,
            resourcesDirectory: Self.resources,
            packageRoot: worktree,
            directoryExists: { $0.path.hasPrefix("/Applications/Trail.app/") }
        )
        #expect(gone.path == "/Applications/Trail.app/Contents/Resources/runners/ios")
        // The environment still wins.
        let overridden = TrailDaemonConfiguration.runnerSources(
            named: "ios",
            override: "/somewhere/else",
            preferDevelopmentTree: true,
            resourcesDirectory: Self.resources,
            packageRoot: worktree,
            directoryExists: { _ in true }
        )
        #expect(overridden.path == "/somewhere/else")
    }

    @Test("No bundle at all is not a crash")
    func toleratesNoBundle() {
        let resolved = TrailDaemonConfiguration.runnerSources(
            named: "ios",
            override: nil,
            resourcesDirectory: nil,
            directoryExists: { _ in true }
        )
        #expect(resolved.path.hasSuffix("/ios"))
    }

    // MARK: Android Runner APK: worktree output vs the copy bundled at Desktop build time

    private static let bundledAndroid = URL(
        fileURLWithPath: "/Applications/Trail.app/Contents/Resources/runners/android")
    private static let worktreeRoot = URL(fileURLWithPath: "/work/Trail")

    @Test("A development build prefers the worktree APK over the bundled one")
    func developmentPrefersTheWorktreeArtifact() {
        let resolved = TrailDaemonConfiguration.androidDevelopmentArtifacts(
            sourceDirectory: Self.bundledAndroid,
            sourceOverride: nil,
            artifactsOverride: nil,
            developmentBuild: true,
            packageRoot: Self.worktreeRoot,
            hasPackagedArtifact: { $0.path.hasPrefix("/work/Trail/") }
        )
        #expect(resolved.path == "/work/Trail/android/app/build/trail-artifacts")
    }

    @Test("Without a packaged worktree APK the bundled tree answers, as before")
    func fallsBackToTheBundledTree() {
        let resolved = TrailDaemonConfiguration.androidDevelopmentArtifacts(
            sourceDirectory: Self.bundledAndroid,
            sourceOverride: nil,
            artifactsOverride: nil,
            developmentBuild: true,
            packageRoot: Self.worktreeRoot,
            hasPackagedArtifact: { _ in false }
        )
        #expect(resolved.path.hasPrefix("/Applications/Trail.app/"))
        #expect(resolved.path.hasSuffix("/app/build/trail-artifacts"))
    }

    @Test("A shipped build never reads the path baked from the author's machine")
    func shippedBuildIgnoresTheWorktree() {
        let resolved = TrailDaemonConfiguration.androidDevelopmentArtifacts(
            sourceDirectory: Self.bundledAndroid,
            sourceOverride: nil,
            artifactsOverride: nil,
            developmentBuild: false,
            packageRoot: Self.worktreeRoot,
            hasPackagedArtifact: { _ in true }
        )
        #expect(resolved.path.hasPrefix("/Applications/Trail.app/"))
    }

    @Test("TRAIL_RUNNER_ANDROID_ARTIFACTS always wins, shipped or not")
    func artifactsOverrideWins() {
        for development in [true, false] {
            let resolved = TrailDaemonConfiguration.androidDevelopmentArtifacts(
                sourceDirectory: Self.bundledAndroid,
                sourceOverride: nil,
                artifactsOverride: "/custom/artifacts",
                developmentBuild: development,
                packageRoot: Self.worktreeRoot,
                hasPackagedArtifact: { _ in true }
            )
            #expect(resolved.path == "/custom/artifacts")
        }
    }

    @Test("TRAIL_RUNNER_ANDROID_SOURCE pins one tree and turns the worktree preference off")
    func sourceOverridePinsTheTree() {
        let resolved = TrailDaemonConfiguration.androidDevelopmentArtifacts(
            sourceDirectory: URL(fileURLWithPath: "/pinned/android"),
            sourceOverride: "/pinned/android",
            artifactsOverride: nil,
            developmentBuild: true,
            packageRoot: Self.worktreeRoot,
            hasPackagedArtifact: { _ in true }
        )
        #expect(resolved.path == "/pinned/android/app/build/trail-artifacts")
    }

    @Test("A shipped app installs the Trail Microphone driver it carries")
    func microphoneDriverInsideTheApp() {
        let resolved = TrailDaemonConfiguration.microphoneDriverBundle(
            override: nil,
            resourcesDirectory: Self.resources,
            directoryExists: { _ in true }
        )
        #expect(resolved?.path == "/Applications/Trail.app/Contents/Library/Audio/TrailMicrophone.driver")
        #expect(TrailDaemonConfiguration.microphoneDriverBundle(
            override: nil, resourcesDirectory: Self.resources, directoryExists: { _ in false }
        ) == nil)
        #expect(TrailDaemonConfiguration.microphoneDriverBundle(
            override: nil, resourcesDirectory: URL(fileURLWithPath: "/usr/local/bin"), directoryExists: { _ in true }
        ) == nil)
        #expect(TrailDaemonConfiguration.microphoneDriverBundle(
            override: "/tmp/driver", resourcesDirectory: Self.resources, directoryExists: { _ in false }
        )?.path == "/tmp/driver")
    }
}

