import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailAndroidShared

private let settingsStart =
    "I/ActivityTaskManager(  504): START u0 {flg=0x10000000 cmp=com.android.settings/.Settings} from uid 2000"
private let settingsDisplayed =
    "I/ActivityTaskManager(  504): Displayed com.android.settings/.Settings: +1s519ms"
private let homeStart =
    "I/ActivityTaskManager(  504): START u0 {act=android.intent.action.MAIN cat=[android.intent.category.HOME] flg=0x10000100 cmp=com.google.android.apps.nexuslauncher/.NexusLauncherActivity} from uid 0"
private let settingsKilled =
    "I/ActivityManager(  504): Killing 27030:com.android.settings/1000 (adj 700): stop com.android.settings due to from pid 27372"
private let settingsDied =
    "W/ActivityTaskManager(  504): Force removing ActivityRecord{a2078a1 u0 com.android.settings/.Settings} t298 f}}: app died"
private let permissionDialog =
    "I/ActivityTaskManager(  504): START u0 {cmp=com.google.android.permissioncontroller/androidx.activity.ComponentActivity} from uid 10123"

@Suite("Android ActivityManager parser")
struct AndroidActivityManagerLineParserTests {
    @Test("parses real ActivityManager event forms")
    func eventForms() {
        #expect(AndroidActivityManagerLineParser.event(settingsStart) == .foreground(
            "com.android.settings"
        ))
        #expect(AndroidActivityManagerLineParser.event(settingsDisplayed) == .foreground(
            "com.android.settings"
        ))
        #expect(AndroidActivityManagerLineParser.event(homeStart) == .home)
        #expect(AndroidActivityManagerLineParser.event(settingsKilled) == .exited(
            "com.android.settings"
        ))
        #expect(AndroidActivityManagerLineParser.event(settingsDied) == .exited(
            "com.android.settings"
        ))
        #expect(AndroidActivityManagerLineParser.event(permissionDialog) == .systemUI("com.google.android.permissioncontroller"))
        #expect(AndroidActivityManagerLineParser.event(
            "I/ActivityManager( 504): Start proc 123:com.example/u0a123 for service"
        ) == .started("com.example"))
        #expect(AndroidActivityManagerLineParser.event(
            "I/ActivityManager( 504): Start proc 124:com.example:remote/u0a123 for service"
        ) == .started("com.example"))
    }

    @Test("replay preserves arrival order and does not infer Home after an exit")
    func replay() {
        #expect(AndroidActivityManagerLineParser.replay([
            settingsStart,
            settingsDisplayed,
            homeStart,
        ]) == .home)
        #expect(AndroidActivityManagerLineParser.replay([
            settingsStart,
            settingsKilled,
        ]) == .unknown)
        #expect(AndroidActivityManagerLineParser.replay([
            "I/ActivityTaskManager(  504): START u0 {cmp=com.example/.Main} from uid 2000",
            settingsKilled,
        ]) == .application("com.example"))
        #expect(AndroidActivityManagerLineParser.replay([settingsStart, permissionDialog]) == .systemUI(owner: "com.google.android.permissioncontroller"))
        #expect(AndroidActivityManagerLineParser.replay(["noise"]) == .unknown)
    }

    @Test("dumpsys distinguishes application, system UI, Home and unknown")
    func dumpsys() {
        #expect(AndroidActivityManagerLineParser.dumpsysSurface("" ) == .unknown)
        #expect(AndroidActivityManagerLineParser.dumpsysSurface(
            "ACTIVITY MANAGER ACTIVITIES\n  no resumed activity"
        ) == .home)
        #expect(AndroidActivityManagerLineParser.dumpsysSurface(
            "topResumedActivity=ActivityRecord{881b55b u0 com.example/.MainActivity} t33}"
        ) == .application("com.example"))
        #expect(AndroidActivityManagerLineParser.dumpsysSurface(
            "mResumedActivity: ActivityRecord{bb21 u10 com.android.systemui/.recents.RecentsActivity} t4}"
        ) == .systemUI(owner: "com.android.systemui"))
    }

    @Test("launcher parser selects the final resolved component")
    func launcher() {
        #expect(AndroidActivityManagerLineParser.launcherApplicationID(
            "priority=0\ncom.google.android.apps.nexuslauncher/.NexusLauncherActivity\n"
        ) == "com.google.android.apps.nexuslauncher")
        #expect(AndroidActivityManagerLineParser.launcherApplicationID("No activity found\n") == nil)
    }
}

@Suite("Android application-context provider")
struct AndroidApplicationContextProviderTests {
    @Test("Home is resolved for the device's current user")
    func homeResolutionCarriesTheCurrentUser() async throws {
        let executor = ApplicationContextCommandExecutor(
            results: [
                .success(output: Self.launcherDump),
                .success(output: "com.google.android.apps.nexuslauncher/.NexusLauncherActivity\n"),
            ],
            currentUser: "150\n"
        )
        let provider = AndroidApplicationContextProvider(
            serial: "R5CT",
            adbPath: "/sdk/platform-tools/adb",
            commandExecutor: executor,
            eventStreamOpener: ReplayApplicationContextEventStreamOpener(lines: []),
            clock: FakeRuntimeClock(now: 42),
            generation: 7
        )

        _ = try await provider.reconcile()

        let commands = await executor.observedCommands()
        #expect(commands[1].arguments == [
            "-s", "R5CT", "shell", "cmd", "package", "resolve-activity", "--user", "150", "--brief",
            "-a", "android.intent.action.MAIN",
            "-c", "android.intent.category.HOME",
        ])
    }

    @Test("reconcile uses dumpsys, resolves Home once and advances generation sequence")
    func reconcileAndSequence() async throws {
        let executor = ApplicationContextCommandExecutor(results: [
            .success(output: Self.launcherDump),
            .success(output: "com.google.android.apps.nexuslauncher/.NexusLauncherActivity\n"),
            .success(output: Self.settingsDump),
        ])
        let provider = AndroidApplicationContextProvider(
            serial: "emulator-5554",
            adbPath: "/sdk/platform-tools/adb",
            commandExecutor: executor,
            eventStreamOpener: ReplayApplicationContextEventStreamOpener(lines: []),
            clock: FakeRuntimeClock(now: 42),
            generation: 7
        )

        let first = try await provider.reconcile()
        let second = try await provider.reconcile()

        #expect(first.surface == .home)
        #expect(first.generation == 7)
        #expect(first.sequence == 1)
        #expect(first.observedAtMonotonicNanoseconds == 42)
        #expect(second.surface == .application("com.android.settings"))
        #expect(second.sequence == 2)

        let commands = await executor.observedCommands()
        #expect(commands.map(\.arguments) == [
            ["-s", "emulator-5554", "shell", AndroidApplicationContextProvider.reconcileScript],
            [
                "-s", "emulator-5554", "shell", "cmd", "package", "resolve-activity", "--user", "0", "--brief",
                "-a", "android.intent.action.MAIN",
                "-c", "android.intent.category.HOME",
            ],
            ["-s", "emulator-5554", "shell", AndroidApplicationContextProvider.reconcileScript],
        ])
    }

    @Test("reconcile reads the process list: an app absent from it does not run (T15)")
    func reconcileProcessList() async throws {
        let executor = ApplicationContextCommandExecutor(results: [
            .success(output: Self.launcherDump + "--trail-process-list--\n\ninit\n[kworker/0:2]\ncom.example\ncom.example:remote\n"),
            .success(output: "com.google.android.apps.nexuslauncher/.NexusLauncherActivity\n"),
        ])
        let provider = AndroidApplicationContextProvider(
            serial: "emulator-5554",
            adbPath: "adb",
            commandExecutor: executor,
            eventStreamOpener: ReplayApplicationContextEventStreamOpener(lines: []),
            clock: FakeRuntimeClock(now: 42),
            generation: 7
        )

        let observation = try await provider.reconcile()

        #expect(observation.surface == .home)
        #expect(observation.runState?.complete == true)
        #expect(observation.runState?.isRunning("com.example") == true)
        #expect(observation.runState?.isRunning("com.android.settings") == false)
        let previous = ApplicationPresenceReducer.reduce(
            selectedApplicationID: "com.android.settings",
            previous: nil,
            observation: try ApplicationContextObservation(
                surface: .application("com.android.settings"), generation: 6, sequence: 1,
                observedAtMonotonicNanoseconds: 1
            )
        )
        let presence = ApplicationPresenceReducer.reduce(
            selectedApplicationID: "com.android.settings",
            previous: previous,
            observation: observation
        )
        #expect(presence.presence == .notRunning)
        #expect(presence.origin == .observed)
    }

    @Test("a dead app the activity stack still lists as resumed is not in front")
    func reconcileDeadResumedApp() async throws {
        let executor = ApplicationContextCommandExecutor(results: [
            .success(output: Self.settingsDump + "--trail-process-list--\ninit\ncom.example\n"),
            .success(output: "com.google.android.apps.nexuslauncher/.NexusLauncherActivity\n"),
        ])
        let provider = AndroidApplicationContextProvider(
            serial: "emulator-5554",
            adbPath: "adb",
            commandExecutor: executor,
            eventStreamOpener: ReplayApplicationContextEventStreamOpener(lines: []),
            clock: FakeRuntimeClock(now: 42),
            generation: 7
        )
        let observation = try await provider.reconcile()
        #expect(observation.surface == .unknown)
        #expect(observation.runState?.isRunning("com.android.settings") == false)
    }

    @Test("push stream uses filtered logcat and advances the same sequence")
    func pushSequence() async throws {
        let opener = CapturingApplicationContextEventStreamOpener(lines: [
            settingsStart,
            permissionDialog,
            homeStart,
        ])
        let provider = AndroidApplicationContextProvider(
            serial: "emulator-5554",
            adbPath: "adb",
            commandExecutor: ApplicationContextCommandExecutor(results: []),
            eventStreamOpener: opener,
            clock: FakeRuntimeClock(now: 99),
            generation: 12
        )
        let stream = try await provider.observe()
        var iterator = stream.makeAsyncIterator()

        let app = try #require(try await iterator.next())
        let systemUI = try #require(try await iterator.next())
        let home = try #require(try await iterator.next())

        #expect(app.surface == .application("com.android.settings"))
        #expect(systemUI.surface == .systemUI(owner: "com.google.android.permissioncontroller"))
        #expect(home.surface == .home)
        #expect([app.sequence, systemUI.sequence, home.sequence] == [1, 2, 3])
        #expect([app.generation, systemUI.generation, home.generation] == [12, 12, 12])
        #expect(await opener.command()?.arguments == [
            "-s", "emulator-5554",
            "logcat", "-T", "1", "-v", "brief",
            "ActivityTaskManager:I", "ActivityManager:I", "*:S",
        ])
    }

    @Test("an app that dies is not running, in front or behind; system processes stay quiet (T15)")
    func runState() async throws {
        let exampleStart = "I/ActivityTaskManager(  504): START u0 {cmp=com.example/.Main} from uid 2000"
        let opener = CapturingApplicationContextEventStreamOpener(lines: [
            settingsStart,
            "I/ActivityManager(  504): Start proc 9:com.android.vending/u0a9 for service",
            "I/ActivityManager(  504): Killing 9:com.android.vending/u0a9 (adj 900): empty",
            settingsKilled,
            settingsDied,
            homeStart,
            exampleStart,
            "I/ActivityManager(  504): Start proc 31:com.android.settings/1000 for activity",
            "I/ActivityManager(  504): Killing 31:com.android.settings/1000 (adj 700): stop",
        ])
        let provider = AndroidApplicationContextProvider(
            serial: "emulator-5554",
            adbPath: "adb",
            commandExecutor: ApplicationContextCommandExecutor(results: []),
            eventStreamOpener: opener,
            clock: FakeRuntimeClock(now: 99),
            generation: 12
        )
        let stream = try await provider.observe()
        var iterator = stream.makeAsyncIterator()

        let app = try #require(try await iterator.next())
        #expect(app.runState?.isRunning("com.android.settings") == true)
        // The vending start and kill emit nothing; the settings kill does, and the duplicate
        // `Force removing` line after it does not.
        let killed = try #require(try await iterator.next())
        #expect(killed.surface == .unknown)
        #expect(killed.runState?.isRunning("com.android.settings") == false)
        let home = try #require(try await iterator.next())
        #expect(home.surface == .home)
        #expect(home.runState?.isRunning("com.android.settings") == false)
        let example = try #require(try await iterator.next())
        #expect(example.surface == .application("com.example"))
        // Settings relaunched behind com.example, then died there: both are reported, on the
        // surface still in front.
        let relaunched = try #require(try await iterator.next())
        #expect(relaunched.surface == .application("com.example"))
        #expect(relaunched.runState?.isRunning("com.android.settings") == true)
        let diedBehind = try #require(try await iterator.next())
        #expect(diedBehind.surface == .application("com.example"))
        #expect(diedBehind.runState?.isRunning("com.android.settings") == false)
        #expect(diedBehind.sequence == 6)

        let presence = ApplicationPresenceReducer.reduce(
            selectedApplicationID: "com.android.settings",
            previous: nil,
            observation: home
        )
        #expect(presence.presence == .notRunning)
    }

    @Test("normal stream completion is surfaced as a typed transport failure")
    func typedStreamCompletion() async throws {
        let provider = AndroidApplicationContextProvider(
            serial: "emulator-5554",
            adbPath: "adb",
            commandExecutor: ApplicationContextCommandExecutor(results: []),
            eventStreamOpener: ReplayApplicationContextEventStreamOpener(lines: [settingsStart]),
            clock: FakeRuntimeClock(now: 1),
            generation: 1
        )
        let stream = try await provider.observe()
        var iterator = stream.makeAsyncIterator()
        _ = try #require(try await iterator.next())

        do {
            _ = try await iterator.next()
            Issue.record("Expected the completed ActivityManager stream to fail")
        } catch let error as TrailError {
            #expect(error.code == .hostTransportUnavailable)
            #expect(error.retryable)
        }
    }

    @Test("stop cancels and drains the underlying event stream")
    func stopDrainsStream() async throws {
        let probe = ApplicationContextTerminationProbe()
        let provider = AndroidApplicationContextProvider(
            serial: "emulator-5554",
            adbPath: "adb",
            commandExecutor: ApplicationContextCommandExecutor(results: []),
            eventStreamOpener: NeverEndingApplicationContextEventStreamOpener(probe: probe),
            clock: FakeRuntimeClock(now: 1),
            generation: 1
        )
        let stream = try await provider.observe()
        let waiter = Task {
            var iterator = stream.makeAsyncIterator()
            return try await iterator.next()
        }
        await Task.yield()

        await provider.stop()
        _ = try? await waiter.value

        #expect(probe.wasTerminated())
    }

    private static let launcherDump = """
        ACTIVITY MANAGER ACTIVITIES (dumpsys activity activities)
          topResumedActivity=ActivityRecord{11aa u0 com.google.android.apps.nexuslauncher/.NexusLauncherActivity} t2}
        """
    private static let settingsDump = """
        ACTIVITY MANAGER ACTIVITIES (dumpsys activity activities)
          topResumedActivity=ActivityRecord{881b55b u0 com.android.settings/.Settings} t33}
        """
}

private actor ApplicationContextCommandExecutor: AndroidCommandExecuting {
    private var results: [AndroidCommandResult]
    private var commands: [AndroidCommand] = []
    private let currentUser: String

    init(results: [AndroidCommandResult], currentUser: String = "0\n") {
        self.results = results
        self.currentUser = currentUser
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> AndroidCommandResult {
        // `am get-current-user` is answered here and kept out of the observed commands.
        if command.arguments.suffix(2) == ["am", "get-current-user"] {
            return .success(output: currentUser)
        }
        commands.append(command)
        guard !results.isEmpty else {
            throw TrailError(code: .internal, message: "Unexpected command")
        }
        return results.removeFirst()
    }

    func observedCommands() -> [AndroidCommand] { commands }
}

private extension AndroidCommandResult {
    static func success(output: String) -> Self {
        Self(termination: .exited(0), standardOutput: output, standardError: "")
    }
}

private struct ReplayApplicationContextEventStreamOpener:
    AndroidApplicationContextEventStreamOpening
{
    let lines: [String]

    func open(_: AndroidCommand) -> AndroidApplicationContextEventStream {
        let pair = AndroidApplicationContextLineStream.makeStream()
        lines.forEach { pair.continuation.yield($0) }
        pair.continuation.finish()
        return AndroidApplicationContextEventStream(lines: pair.stream) {
            pair.continuation.finish()
        }
    }
}

private actor ApplicationContextCommandCapture {
    private var value: AndroidCommand?

    func set(_ command: AndroidCommand) { value = command }
    func get() -> AndroidCommand? { value }
}

private struct CapturingApplicationContextEventStreamOpener:
    AndroidApplicationContextEventStreamOpening
{
    let lines: [String]
    private let capture = ApplicationContextCommandCapture()

    func open(_ command: AndroidCommand) -> AndroidApplicationContextEventStream {
        let pair = AndroidApplicationContextLineStream.makeStream()
        let task = Task {
                await capture.set(command)
                lines.forEach { pair.continuation.yield($0) }
                pair.continuation.finish()
        }
        pair.continuation.onTermination = { @Sendable _ in task.cancel() }
        return AndroidApplicationContextEventStream(lines: pair.stream) {
            task.cancel()
            pair.continuation.finish()
        }
    }

    func command() async -> AndroidCommand? { await capture.get() }
}

private final class ApplicationContextTerminationProbe: Sendable {
    private let terminated = Mutex(false)

    func markTerminated() {
        terminated.withLock { $0 = true }
    }

    func wasTerminated() -> Bool {
        terminated.withLock { $0 }
    }
}

private struct NeverEndingApplicationContextEventStreamOpener:
    AndroidApplicationContextEventStreamOpening
{
    let probe: ApplicationContextTerminationProbe

    func open(_: AndroidCommand) -> AndroidApplicationContextEventStream {
        let pair = AndroidApplicationContextLineStream.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        pair.continuation.onTermination = { @Sendable _ in probe.markTerminated() }
        return AndroidApplicationContextEventStream(lines: pair.stream) {
            pair.continuation.finish()
        }
    }
}
