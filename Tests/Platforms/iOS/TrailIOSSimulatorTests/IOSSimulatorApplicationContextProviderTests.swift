import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("iOS FrontBoard application context")
struct IOSSimulatorApplicationContextProviderTests {
    @Test("Parser accepts measured FrontBoard transitions")
    func measuredLines() {
        #expect(FrontBoardLineParser.event(Self.line(
            bundleID: "com.apple.mobilecal",
            pid: 94_888,
            field: "visibility",
            value: "Foreground"
        )) == .foreground("com.apple.mobilecal"))
        #expect(FrontBoardLineParser.event(Self.line(
            bundleID: "com.apple.Preferences",
            pid: 53_814,
            field: "visibility",
            value: "Background"
        )) == .background("com.apple.Preferences"))
        #expect(FrontBoardLineParser.event(Self.line(
            bundleID: "com.apple.Preferences",
            pid: 43_452,
            field: "task state",
            value: "Not Running"
        )) == .terminated("com.apple.Preferences"))
        // Measured on iOS 27.2 (iPhone Duo): a cold launch sets visibility before the pid exists.
        #expect(FrontBoardLineParser.event(Self.line(
            bundleID: "com.apple.Preferences",
            pid: -1,
            field: "visibility",
            value: "Foreground"
        )) == .foreground("com.apple.Preferences"))
    }

    @Test("Only SpringBoard's FrontBoard workspace drives the foreground surface")
    func predicateExcludesInputUIWorkspace() {
        // iOS 27.2: InputUI logs `Background` for an app SpringBoard still shows in front.
        #expect(FrontBoardLineParser.logPredicate.contains("process == \"SpringBoard\""))
        #expect(FrontBoardLineParser.logPredicate.contains("subsystem == \"com.apple.FrontBoard\""))
        #expect(FrontBoardLineParser.logPredicate.contains("category == \"Process\""))
        #expect(FrontBoardLineParser.logPredicate.contains("category == \"ProcessWorkspace\""))
    }

    @Test("A workspace leaving the screen clears an app whose Background was never logged")
    func workspaceStateHealsMissingBackground() {
        // Measured on iOS 27.2 (iPhone Duo): the sample went from FV-Focal to off screen with no
        // `Background` line; its next workspace change still came from XX-None.
        let sample = "com.trail.sample.nativeios"
        let foreground = Self.line(bundleID: sample, pid: 45_646, field: "visibility", value: "Foreground")
        let prewarm = Self.workspaceLine(bundleID: sample, pid: 45_646, from: "XX-None[0]", to: "BG-Active[40]")
        #expect(FrontBoardLineParser.event(prewarm) == .background(sample))
        #expect(FrontBoardLineParser.replay([foreground, prewarm]) == .home)
        // Staying on the screen is not a background.
        let focal = Self.workspaceLine(bundleID: sample, pid: 45_646, from: "FV-Focal[100]", to: "FV-Focal[101]")
        #expect(FrontBoardLineParser.event(focal) == .onScreen(sample, priority: 101))
        #expect(FrontBoardLineParser.replay([foreground, focal]) == .application(sample))
    }

    @Test("A split screen shows both apps; focus follows SpringBoard's keyboard focus")
    func splitScreenFocus() throws {
        // Measured on iOS 27.2 (iPhone Duo): Safari opened beside the sample. A touch
        // on either side logs no workspace change, only the keyboard focus moving.
        let sample = "com.trail.sample.nativeios"
        let safari = "com.apple.mobilesafari"
        let lines = [
            Self.workspaceLine(bundleID: sample, pid: 17_372, from: "XX-None[0]", to: "FV-Focal[100]"),
            Self.workspaceLine(bundleID: sample, pid: 17_372, from: "FV-Focal[100]", to: "FV-Focal[101]"),
            Self.workspaceLine(bundleID: safari, pid: 19_295, from: "XX-None[0]", to: "FV-Focal[100]"),
            Self.line(bundleID: safari, pid: 19_295, field: "visibility", value: "Foreground"),
            Self.workspaceLine(bundleID: sample, pid: 17_372, from: "FV-Focal[101]", to: "FV-Focal[100]"),
            Self.workspaceLine(bundleID: safari, pid: 19_295, from: "FV-Focal[100]", to: "FV-Focal[101]"),
        ]
        let split = try #require(FrontBoardLineParser.replayVisible(lines))
        #expect(split.top == safari)
        #expect(split.onScreen == [safari, sample])

        // A touch on the sample's side.
        let touch = Self.focusLine(from: safari, fromScene: "B659FC7E-BFEB-458D-B9B9-7ADE0EC199C6",
                                   to: sample, toScene: "BA7BDA2A-DD00-4F38-84C8-819F3E56B28D")
        #expect(FrontBoardLineParser.event(touch) == .focus(scene: "\(sample)-BA7BDA2A-DD00-4F38-84C8-819F3E56B28D"))
        let tapped = try #require(FrontBoardLineParser.replayVisible(lines + [touch]))
        #expect(tapped.top == sample)
        #expect(tapped.onScreen == [sample, safari])
        // Performance samples the same app the context reports, with its process.
        #expect(FrontBoardLineParser.foregroundProcess(in: lines + [touch])
            == .init(applicationID: sample, processID: 17_372))

        // And back on Safari's.
        let back = Self.focusLine(from: sample, fromScene: "BA7BDA2A-DD00-4F38-84C8-819F3E56B28D",
                                  to: safari, toScene: "B659FC7E-BFEB-458D-B9B9-7ADE0EC199C6")
        #expect(try #require(FrontBoardLineParser.replayVisible(lines + [touch, back])).top == safari)

        // Safari leaves (`FG-Active` on its way out): the sample is alone on screen.
        let alone = try #require(FrontBoardLineParser.replayVisible(lines + [touch, back,
            Self.workspaceLine(bundleID: safari, pid: 19_295, from: "FV-Focal[101]", to: "FG-Active[90]"),
            Self.workspaceLine(bundleID: sample, pid: 17_372, from: "FV-Focal[100]", to: "FV-Focal[101]"),
        ]))
        #expect(alone.onScreen == [sample])

        // A production app names its scene `<bundle>-default`, not `<bundle>-<UUID>` (measured).
        let exampleApp = "com.example.SampleApp.beta"
        let withExampleApp = lines + [
            Self.workspaceLine(bundleID: safari, pid: 19_295, from: "FV-Focal[101]", to: "FG-Active[90]"),
            Self.workspaceLine(bundleID: exampleApp, pid: 42_323, from: "XX-None[0]", to: "FV-Focal[100]"),
            Self.workspaceLine(bundleID: exampleApp, pid: 42_323, from: "FV-Focal[100]", to: "FV-Focal[101]"),
            Self.focusLine(from: exampleApp, fromScene: "default", to: sample, toScene: "BA7BDA2A-DD00-4F38-84C8-819F3E56B28D"),
        ]
        #expect(try #require(FrontBoardLineParser.replayVisible(withExampleApp)).top == sample)
        let exampleAppTouched = withExampleApp + [
            Self.focusLine(from: sample, fromScene: "BA7BDA2A-DD00-4F38-84C8-819F3E56B28D", to: exampleApp, toScene: "default"),
        ]
        #expect(try #require(FrontBoardLineParser.replayVisible(exampleAppTouched)).top == exampleApp)

        // The keyboard's own workspace is not an app beside the user's.
        let keyboard = Self.workspaceLine(bundleID: "com.apple.InputUI", pid: 1, from: "XX-None[0]", to: "FV-Focal[100]")
        #expect(FrontBoardLineParser.event(keyboard) == nil)
    }

    @Test("App Library in front means no app is")
    func appLibraryIsHome() {
        let sample = "com.trail.sample.nativeios"
        let library = "com.apple.DocumentManager.DockFolderViewService"
        let foreground = Self.line(bundleID: sample, pid: 45_646, field: "visibility", value: "Foreground")
        let libraryForeground = Self.line(bundleID: library, pid: 49_437, field: "visibility", value: "Foreground")
        let libraryBackground = Self.line(bundleID: library, pid: 49_437, field: "visibility", value: "Background")
        #expect(FrontBoardLineParser.event(libraryForeground) == .home)
        #expect(FrontBoardLineParser.event(libraryBackground) == nil)
        #expect(FrontBoardLineParser.replay([foreground, libraryForeground]) == .home)
        #expect(FrontBoardLineParser.replay([foreground, libraryForeground, libraryBackground]) == .home)
    }

    @Test("Replay keeps the latest top app and distinguishes unknown from Home")
    func replay() {
        let preferences = Self.line(
            bundleID: "com.apple.Preferences",
            pid: 53_814,
            field: "visibility",
            value: "Foreground"
        )
        let calendar = Self.line(
            bundleID: "com.apple.mobilecal",
            pid: 94_888,
            field: "visibility",
            value: "Foreground"
        )
        #expect(FrontBoardLineParser.replay([preferences, calendar]) == .application("com.apple.mobilecal"))
        #expect(FrontBoardLineParser.replay([
            preferences,
            Self.line(
                bundleID: "com.apple.Preferences",
                pid: 53_814,
                field: "visibility",
                value: "Background"
            ),
        ]) == .home)
        #expect(FrontBoardLineParser.replay(["unrelated log line"]) == .unknown)
    }

    @Test("A system prompt over the app falls back to the app, not Home")
    func systemPromptFallsBackToRequestingApp() {
        // Measured on iOS 27.2 (iPhone Duo): the Contacts limited-access sheet comes and goes
        // over the app that asked, which never logs `Foreground` again.
        let sample = "com.trail.sample.nativeios"
        let prompt = "com.apple.ContactsUI.LimitedAccessPromptView"
        let lines = [
            Self.line(bundleID: sample, pid: 69_977, field: "visibility", value: "Foreground"),
            Self.line(bundleID: "com.example.SampleApp", pid: 67_724, field: "visibility", value: "Background"),
            Self.line(bundleID: prompt, pid: -1, field: "visibility", value: "Background"),
            Self.line(bundleID: prompt, pid: -1, field: "visibility", value: "Foreground"),
            Self.line(bundleID: prompt, pid: 85_909, field: "visibility", value: "Background"),
        ]
        #expect(FrontBoardLineParser.replay(lines) == .application(sample))
        #expect(FrontBoardLineParser.replay(lines + [
            Self.line(bundleID: sample, pid: 69_977, field: "visibility", value: "Background"),
        ]) == .home)
    }

    @Test("Widget renderer processes never become the foreground app")
    func ignoresNonAppProcesses() {
        #expect(FrontBoardLineParser.event(Self.line(
            bundleID: "com.apple.chrono.WidgetRenderer-Default",
            pid: 94_462,
            field: "visibility",
            value: "Foreground"
        )) == nil)
    }

    @Test("The run record follows FrontBoard: any event runs an app, its end stops it")
    func runRecord() {
        let exampleApp = "com.example.SampleApp"
        let safari = "com.apple.mobilesafari"
        let lines = [
            Self.line(bundleID: exampleApp, pid: 55_569, field: "visibility", value: "Foreground"),
            Self.line(bundleID: exampleApp, pid: 55_569, field: "visibility", value: "Background"),
            Self.line(bundleID: safari, pid: 55_600, field: "visibility", value: "Foreground"),
            Self.line(bundleID: exampleApp, pid: 55_569, field: "task state", value: "Not Running"),
        ]
        let covered = FrontBoardRunningApplications.replay(lines, complete: true)
        #expect(covered.state?.isRunning(exampleApp) == false)
        #expect(covered.state?.isRunning(safari) == true)
        #expect(covered.state?.isRunning("com.never.seen") == false)
        let partial = FrontBoardRunningApplications.replay(lines, complete: false)
        #expect(partial.state?.isRunning("com.never.seen") == nil)
        // A relaunch seen live wins over the history's end.
        var live = FrontBoardRunningApplications()
        live.apply(.foreground(exampleApp))
        #expect(covered.overridden(by: live).state?.isRunning(exampleApp) == true)
        #expect(IOSSimulatorApplicationContextProvider.historyCoversBoot(secondsSinceBoot: 600))
        #expect(!IOSSimulatorApplicationContextProvider.historyCoversBoot(secondsSinceBoot: 86_400))
        #expect(!IOSSimulatorApplicationContextProvider.historyCoversBoot(secondsSinceBoot: nil))
    }

    @Test("History is read from the boot on, at most two hours")
    func historyWindowStopsAtBoot() {
        #expect(IOSSimulatorApplicationContextProvider.historyWindow(secondsSinceBoot: 30) == "2m")
        #expect(IOSSimulatorApplicationContextProvider.historyWindow(secondsSinceBoot: 600) == "12m")
        #expect(IOSSimulatorApplicationContextProvider.historyWindow(secondsSinceBoot: 86_400) == "120m")
        #expect(IOSSimulatorApplicationContextProvider.historyWindow(secondsSinceBoot: nil) == "120m")
    }

    @Test("A reconcile that raced a live transition does not bring the old app back")
    func reconcileRacingLiveTransitionKeepsLiveSurface() async throws {
        let sample = "com.trail.sample.nativeios"
        let settings = "com.apple.Preferences"
        let history = [Self.line(bundleID: sample, pid: 934, field: "visibility", value: "Foreground")]
        let executor = ReconcileCommandExecutor(output: history.joined(separator: "\n"))
        let provider = IOSSimulatorApplicationContextProvider(udid: "sim", commandExecutor: executor)
        let (_, continuation) = ApplicationContextObservationStream.makeStream()
        // Settings comes to the front while `log show` is still reading the older history.
        await executor.onRun {
            await provider.consume(
                Self.line(bundleID: settings, pid: 93_797, field: "visibility", value: "Foreground"),
                continuation: continuation
            )
        }

        let observation = try await provider.reconcile()

        #expect(observation.surface == .application(settings))
    }

    @Test("Reconcile seeds the live stack with apps opened before Trail connected")
    func reconcileSeedsLiveStack() async throws {
        let sample = "com.trail.sample.nativeios"
        let prompt = "com.apple.ContactsUI.LimitedAccessPromptView"
        let history = [Self.line(bundleID: sample, pid: 934, field: "visibility", value: "Foreground")]
        let executor = ReconcileCommandExecutor(output: history.joined(separator: "\n"))
        let provider = IOSSimulatorApplicationContextProvider(udid: "sim", commandExecutor: executor)
        let (stream, continuation) = ApplicationContextObservationStream.makeStream()

        #expect(try await provider.reconcile().surface == .application(sample))
        await provider.consume(
            Self.line(bundleID: prompt, pid: 85_909, field: "visibility", value: "Foreground"),
            continuation: continuation
        )
        await provider.consume(
            Self.line(bundleID: prompt, pid: 85_909, field: "visibility", value: "Background"),
            continuation: continuation
        )
        continuation.finish()

        var surfaces: [ApplicationSurface] = []
        for try await observation in stream { surfaces.append(observation.surface) }
        #expect(surfaces == [.application(prompt), .application(sample)])
    }

    private static func focusLine(from: String, fromScene: String, to: String, toScene: String) -> String {
        let token = "com.apple.frontboard.systemappservices/FBSceneManager:sceneID%3A"
        return "2026-10-28 11:32:49.706 Df SpringBoard[12346:7263] "
            + "[com.apple.SpringBoard:KeyboardFocus] [coordinator] appSceneTokenWithFocus "
            + "\(token)\(from)-\(fromScene) -> \(token)\(to)-\(toScene)"
    }

    private static func workspaceLine(bundleID: String, pid: Int, from: String, to: String) -> String {
        "2026-10-27 21:03:52.786 Df SpringBoard[47819:3125c9] "
            + "[com.apple.FrontBoard:ProcessWorkspace] [app<\(bundleID)>:\(pid)] "
            + "Workspace state did change: \(from) --> \(to) (assertion acquired)."
    }

    @Test("Lines from before the boot are dropped, later ones kept")
    func linesSinceBootDropsPreBoot() throws {
        let now = try #require(Self.date("2026-07-26 10:50:00.000"))
        let old = Self.stamped("2026-07-26 10:49:03.000", "old")
        let fresh = Self.stamped("2026-07-26 10:49:50.000", "fresh")
        let kept = IOSSimulatorApplicationContextProvider.linesSinceBoot(
            [old, fresh], secondsSinceBoot: 20, now: now
        )
        #expect(kept == [fresh])
    }

    @Test("A line without a timestamp follows the entry before it")
    func continuationFollowsEntry() throws {
        let now = try #require(Self.date("2026-07-26 10:50:00.000"))
        let lines = [
            Self.stamped("2026-07-26 10:49:03.000", "old"), "  continuation of old",
            Self.stamped("2026-07-26 10:49:50.000", "fresh"), "  continuation of fresh",
        ]
        let kept = IOSSimulatorApplicationContextProvider.linesSinceBoot(
            lines, secondsSinceBoot: 20, now: now
        )
        #expect(kept == Array(lines[2...]))
    }

    @Test("Unreadable timestamps and an unknown boot keep everything; pre-boot foreground no longer wins")
    func unparsableAndUnknownBoot() throws {
        let now = try #require(Self.date("2026-07-26 10:50:00.000"))
        let junk = ["Timestamp Ty Process", "not-a-date 12:00 text"]
        #expect(IOSSimulatorApplicationContextProvider.linesSinceBoot(
            junk, secondsSinceBoot: 20, now: now
        ) == junk)
        let old = Self.stamped("2026-07-26 10:49:03.000", "old")
        #expect(IOSSimulatorApplicationContextProvider.linesSinceBoot(
            [old], secondsSinceBoot: nil, now: now
        ) == [old])
        let foreground = Self.line(
            bundleID: "com.example.app", pid: 1, field: "visibility", value: "Foreground"
        )
        let since = IOSSimulatorApplicationContextProvider.linesSinceBoot(
            [foreground], secondsSinceBoot: 5, now: Date()
        )
        #expect(FrontBoardLineParser.replay(since) == .unknown)
    }

    private static func date(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter.date(from: text)
    }

    private static func stamped(_ time: String, _ text: String) -> String {
        "\(time) Df SpringBoard[1:1] \(text)"
    }

    private static func line(
        bundleID: String,
        pid: Int,
        field: String,
        value: String
    ) -> String {
        "2026-07-26 10:50:18.173 Df SpringBoard[94243:2273d8c] "
            + "[com.apple.FrontBoard:Process] [app<\(bundleID)>:\(pid)] "
            + "Setting process \(field) to: \(value)"
    }
}

/// Answers `log show` with fixed history, running `onRun` first to stage a live transition.
private actor ReconcileCommandExecutor: SimulatorCommandExecuting {
    private let output: String
    private var hook: (@Sendable () async -> Void)?

    init(output: String) {
        self.output = output
    }

    func onRun(_ hook: @escaping @Sendable () async -> Void) {
        self.hook = hook
    }

    func run(
        _: SimulatorCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> SimulatorCommandResult {
        await hook?()
        return SimulatorCommandResult(
            termination: .exited(0),
            standardOutput: output,
            standardError: ""
        )
    }

    nonisolated func start(_: SimulatorCommand) -> any SimulatorRunningCommand {
        preconditionFailure("Reconcile uses only finite Simulator commands.")
    }
}
