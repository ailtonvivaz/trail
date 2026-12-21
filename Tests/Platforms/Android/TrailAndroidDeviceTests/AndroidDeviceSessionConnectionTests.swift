import Foundation
import Synchronization
import Testing
import TrailAndroidADB
import TrailAndroidShared
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailAndroidDevice

/// Lines recorded on the moto g54, one per dumpsys.
let unlockedKeyguard = """
    isKeyguardShowing=false
 User "Owner" (id=0, flags=0x4c13) (current): trustState=UNTRUSTED, trustManaged=0, deviceLocked=0, isActiveUnlockRunning=0
@@trail-keyguard:power
  mWakefulness=Awake
"""

let lockedKeyguard = """
    isKeyguardShowing=true
 User "Owner" (id=0, flags=0x4c13) (current): trustState=UNTRUSTED, trustManaged=0, deviceLocked=1, isActiveUnlockRunning=0
@@trail-keyguard:power
  mWakefulness=Dozing
"""

/// Answers the adb shell reads the Session makes; the keyguard answer can change mid-test.
actor DeviceShell: AndroidCommandExecuting {
    var keyguard = unlockedKeyguard
    var keyguardReads = 0
    /// `sys.user.0.ce_available`: "false" right after a boot, before the first unlock.
    var userStorage = "true"

    /// Every lock screen or hardware button command the Session sent through the adb server's socket.
    var socketCommands: [String] = []
    /// Recorded `adb ... reboot` invocations.
    var rebootSerials: [String] = []
    /// `sys.boot_completed` answer.
    var bootCompleted = "1"
    /// Every command run, in order.
    var commandLog: [[String]] = []
    /// adb serials that no longer exist: a command addressed to one fails like `adb -s` would.
    var goneSerials: Set<String> = []

    func setGone(_ serials: Set<String>) { goneSerials = serials }

    func recordSocket(_ command: String) { socketCommands.append(command) }

    func setKeyguard(_ output: String) { keyguard = output }

    /// What the TalkBack settings read prints; empty reads as off.
    var talkBackSettings = ""
    func turnTalkBackOn() {
        talkBackSettings = "com.google.android.marvin.talkback/com.google.android.marvin.talkback.TalkBackService\n1\n1\n"
    }

    func setBootCompleted(_ value: String) { bootCompleted = value }

    /// While true a keyguard read parks (after counting itself) until `releaseRead()`.
    private var holdsReads = false
    private var parkedRead: CheckedContinuation<Void, Never>?
    func holdReads(_ value: Bool) { holdsReads = value }
    var isReadParked: Bool { parkedRead != nil }

    func releaseRead() {
        parkedRead?.resume()
        parkedRead = nil
    }
    func setUserStorage(_ value: String) { userStorage = value }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        let arguments = command.arguments
        commandLog.append(arguments)
        if arguments.first == "-s", arguments.count > 1, goneSerials.contains(arguments[1]) {
            return AndroidCommandResult(
                termination: .exited(1), standardOutput: "", standardError: "error: device '\(arguments[1])' not found"
            )
        }
        let output: String
        if arguments.contains(AndroidKeyguardObservation.shellScript) {
            keyguardReads += 1
            let answer = keyguard
            if holdsReads { await withCheckedContinuation { parkedRead = $0 } }
            output = answer
        } else if arguments.contains(AndroidApplicationContextProvider.reconcileScript) {
            output = "  topResumedActivity=ActivityRecord{881b55b u0 com.example/.MainActivity} t33}\n"
        } else if arguments.contains(AndroidTalkBackObservation.shellScript) {
            output = talkBackSettings
        } else if arguments.contains("resolve-activity") {
            output = "priority=0\ncom.motorola.launcher3/.Launcher\n"
        } else if arguments.contains("sys.user.0.ce_available") {
            output = userStorage + "\n"
        } else if arguments.contains("sys.boot_completed") {
            output = bootCompleted + "\n"
        } else if arguments.last == "reboot", let idx = arguments.firstIndex(of: "-s"), idx + 1 < arguments.count {
            rebootSerials.append(arguments[idx + 1])
            output = ""
        } else if arguments.contains("pidof") {
            return AndroidCommandResult(termination: .exited(1), standardOutput: "", standardError: "")
        } else {
            output = ""
        }
        return AndroidCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }
}

/// A Runner that answers and records input, and pushes screen changes on demand.
actor FakeRunner: AndroidRunnerSessionCapabilityConnection, AndroidRunnerPushConnection,
    AndroidRunnerFusedMockLocationConnection, AndroidRunnerClipboardToolsConnection
{
    /// The text the clipboard holds; every write replaces it.
    var clipboardText = ""
    /// The next clipboard write fails with this error.
    var clipboardWriteFailure: TrailError?

    func failClipboardWrite(with error: TrailError?) { clipboardWriteFailure = error }

    func readClipboard() async throws -> String { clipboardText }

    func writeClipboard(_ text: String) async throws -> Int {
        if let clipboardWriteFailure { throw clipboardWriteFailure }
        clipboardText = text
        return text.utf8.count
    }

    /// `set <lat>,<lon>` or `clear`, in order (Runner 1.25 fused mock).
    var fusedMockCalls: [String] = []
    /// The next fused mock calls fail with this error.
    var fusedMockFailure: TrailError?

    func failFusedMock(with error: TrailError?) { fusedMockFailure = error }

    func setFusedMockLocation(latitude: Double, longitude: Double) async throws -> AndroidRunnerFusedMockResult {
        if let fusedMockFailure { throw fusedMockFailure }
        fusedMockCalls.append("set \(latitude),\(longitude)")
        return AndroidRunnerFusedMockResult(active: true)
    }

    func clearFusedMockLocation() async throws -> AndroidRunnerFusedMockResult {
        if let fusedMockFailure { throw fusedMockFailure }
        fusedMockCalls.append("clear")
        return AndroidRunnerFusedMockResult(active: false)
    }

    var inputs: [PlatformInputAction] = []
    var perceptions = 0
    /// Like the keyguard's PIN entry: no editable field for accessibility typing.
    var refusesTyping = false

    func setRefusesTyping(_ value: Bool) { refusesTyping = value }
    /// The cable came out: the Runner's socket answers nothing any more.
    var socketClosed = false

    func closeSocket() { socketClosed = true }
    /// The next inputs fail with this error.
    var inputFailure: TrailError?

    func failInputs(with error: TrailError?) { inputFailure = error }

    private func requireSocket() throws {
        if socketClosed {
            throw TrailError(code: .runnerUnavailable, message: "The Android Runner TCP connection closed unexpectedly.")
        }
    }
    private var changes: AsyncStream<Void>.Continuation?

    func pushScreenChange() { changes?.yield() }
    var isSubscribed: Bool { changes != nil }
    private var settingsChanges: AsyncStream<Void>.Continuation?

    /// The Runner's `runner.settings.changed` push (Runner 1.24 watches the rotation lock keys).
    func pushSettingsChange() { settingsChanges?.yield() }
    var isSubscribedToSettings: Bool { settingsChanges != nil }
    func endSettingsPush() { settingsChanges?.finish() }

    func ping() async throws { try requireSocket() }
    func screenGeometry() async throws -> ScreenGeometry {
        try ScreenGeometry(viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 432, height: 960), scale: 2.5)
    }

    func capturePerception(_: PerceptionRequest) async throws -> PlatformPerceptionObservation {
        perceptions += 1
        throw TrailError(code: .capabilityUnavailable, message: "not in this fake")
    }

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        try requireSocket()
        if let inputFailure { throw inputFailure }
        if refusesTyping, case .physical(.typeFocused) = request.action {
            throw TrailError(code: .targetNotActionable, message: "no focused editable field")
        }
        inputs.append(request.action)
        return PlatformActionResult(resolution: nil, resolutionNanoseconds: 0, dispatchNanoseconds: 1)
    }

    /// Every interactive pointer frame the Runner got, in order (it takes one finger).
    var pointerEvents: [InteractivePointerEvent] = []

    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        pointerEvents.append(event)
    }

    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
    func recoverAbsence() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }

    func pushes(_ push: AndroidRunnerPush) async throws -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        switch push {
        case .uiChanged: changes = continuation
        case .settingsChanged: settingsChanges = continuation
        default: continuation.finish()
        }
        return stream
    }
}

func makeConnection(
    shell: DeviceShell,
    routeLost: @escaping AndroidDeviceSessionConnection.RouteLossCheck = { false },
    streamHub: (any AndroidScreenStreamHubbing)? = nil,
    clock: any RuntimeClock = ContinuousRuntimeClock(),
    runner: FakeRunner? = nil,
    shellRunner: any AndroidDeviceShellRunning = ADBServerClient()
) throws -> AndroidDeviceSessionConnection {
    let deviceID = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
    let token = GenerationToken(
        daemonBootID: "daemon", deviceID: deviceID, bootIdentity: "boot", ordinal: 1, sessionID: "s"
    )
    let state = AndroidRunnerGenerationState(deviceKind: "Android device")
    let cleanup = AndroidRunnerSessionCleanup(
        adbPath: "adb",
        serial: "TESTSERIAL01",
        token: token,
        processSupervisor: AndroidRunnerProcessSupervisor(commandExecutor: shell),
        state: state,
        timeoutNanoseconds: 1_000_000_000
    )
    return AndroidDeviceSessionConnection(
        connection: runner,
        cleanup: cleanup,
        adbPath: "adb",
        serial: "TESTSERIAL01",
        commandExecutor: shell,
        applicationProvider: AndroidApplicationProvider(
            adbPath: "adb", serial: "TESTSERIAL01", deviceID: deviceID, commandExecutor: shell
        ),
        applicationContextProvider: AndroidApplicationContextProvider(
            serial: "TESTSERIAL01", adbPath: "adb", commandExecutor: shell, generation: 1
        ),
        operationTimeoutNanoseconds: 1_000_000_000,
        deviceID: deviceID,
        routeLost: routeLost,
        streamHub: streamHub,
        socketShell: { _, command in await shell.recordSocket(command) },
        shellRunner: shellRunner,
        clock: clock
    )
}

/// A mirror whose control socket records what it is sent (scrcpy before the Runner).
final class ControlRecordingHub: AndroidScreenStreamHubbing {
    private final class Log: Sendable {
        let sent = Mutex<[Data]>([])
    }

    private let log = Log()
    var messages: [Data] { log.sent.withLock { $0 } }

    func openScreenStream(geometry _: ScreenGeometry) throws -> any PlatformScreenStreamSubscription {
        throw TrailError(code: .capabilityUnavailable, message: "No stream in this test.")
    }

    func openVisualObservation(geometry _: ScreenGeometry) throws -> any PlatformVisualObservationSubscription {
        throw TrailError(code: .capabilityUnavailable, message: "No visual observation in this test.")
    }

    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
    func recoverAbsence(guestSerial _: String?) async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }

    func controlTarget(
        declaredGeometry _: @Sendable () async throws -> ScreenGeometry
    ) async throws -> AndroidStreamControlTarget {
        AndroidStreamControlTarget(
            videoPixelSize: try ScreenPixelSize(width: 720, height: 1_600),
            send: { [log] messages in log.sent.withLock { $0.append(contentsOf: messages) } }
        )
    }
}

/// One interactive frame from `(id, phase, x, y)` per finger.
func pointerFrame(
    _ gestureID: String,
    _ sequence: UInt64,
    _ fingers: [(UInt8, InteractivePointerPhase, Double, Double)]
) throws -> InteractivePointerEvent {
    try InteractivePointerEvent(
        gestureID: gestureID,
        sequence: sequence,
        contacts: fingers.map { id, phase, x, y in
            try InteractivePointerContact(id: id, phase: phase, point: NormalizedPoint(x: x, y: y))
        }
    )
}

func tap() -> PlatformInputActionRequest {
    PlatformInputActionRequest(
        actionID: "a1",
        action: .physical(.tap(point: try! NormalizedPoint(x: 0.5, y: 0.5)))
    )
}

func elementTap() throws -> PlatformInputActionRequest {
    PlatformInputActionRequest(
        actionID: "a2",
        action: .element(.tap(applicationID: "com.example", target: try ElementTarget(accessibilityIdentifier: "go")))
    )
}

@Suite("Android physical keyguard")
struct AndroidKeyguardTests {
    @Test("The moto g54 lines read as unlocked and as locked with the screen off")
    func parsesRecordedLines() throws {
        let unlocked = try #require(AndroidKeyguardObservation.parse(unlockedKeyguard))
        #expect(!unlocked.keyguardShowing)
        #expect(unlocked.deviceLocked == false)
        #expect(unlocked.screenOn == true)
        #expect(unlocked.lockState == .unlocked)

        let locked = try #require(AndroidKeyguardObservation.parse(lockedKeyguard))
        #expect(locked.keyguardShowing)
        #expect(locked.deviceLocked == true)
        #expect(locked.screenOn == false)
        #expect(locked.lockState == .locked)
    }

    @Test("An answer without the keyguard line is unreadable, not unlocked")
    func unreadable() {
        #expect(AndroidKeyguardObservation.parse("Can't find service: window\n") == nil)
    }
}

@Suite("Android physical device Session", .timeLimit(.minutes(1)))
struct AndroidDeviceSessionConnectionTests {
    @Test("A directed edit stays on its Runner target, even after a refusal")
    func directedInput() async throws {
        let shell = DeviceShell()
        let connection = try makeConnection(shell: shell)
        let runner = FakeRunner()
        await connection.activateRunner(runner)
        #expect(connection.elementGrounding == .runtime)
        let target = try ElementTarget(accessibilityIdentifier: "email", role: .textField)
        let actions: [PlatformInputAction] = [
            .element(.fill(applicationID: "com.example", target: target, text: "A")),
            .element(.type(applicationID: "com.example", target: target, text: "B")),
        ]
        for action in actions {
            _ = try await connection.performInput(PlatformInputActionRequest(actionID: "edit", action: action))
        }
        let refusal = TrailError(code: .targetNotActionable, message: "The field lost focus.")
        await runner.failInputs(with: refusal)
        for action in actions {
            await #expect(throws: refusal) {
                _ = try await connection.performInput(PlatformInputActionRequest(actionID: "refuse", action: action))
            }
        }
        #expect(await runner.inputs == actions)
        #expect(await shell.socketCommands.isEmpty)
        _ = await connection.shutdown()
    }

    @Test("The lock screen locks the Session, covers the app in the context and comes off with it")
    func keyguardLocksAndCovers() async throws {
        let shell = DeviceShell()
        let connection = try makeConnection(shell: shell)
        let runner = FakeRunner()
        await connection.activateRunner(runner)
        while !(await runner.isSubscribed) { await Task.yield() }
        #expect(await connection.deviceLockState() == .unlocked)
        #expect(try await connection.reconcileApplicationContext().surface == .application("com.example"))

        var changes = try await connection.deviceLockChanges().makeAsyncIterator()
        await shell.setKeyguard(lockedKeyguard)
        await runner.pushScreenChange()
        _ = await changes.next()
        #expect(await connection.deviceLockState() == .locked)
        #expect(
            try await connection.reconcileApplicationContext().surface
                == .systemUI(owner: AndroidKeyguardObservation.keyguardOwner)
        )

        // What needs the app is refused with the lock reason; a tap still reaches the screen.
        await #expect(throws: TrailError.deviceLocked(capability: "perception")) {
            _ = try await connection.capturePerception(PerceptionRequest(applicationID: "com.example"))
        }
        await #expect(throws: TrailError.deviceLocked(capability: "input")) {
            _ = try await connection.performInput(try elementTap())
        }
        await #expect(throws: TrailError.deviceLocked(capability: "launchApplication")) {
            try await connection.launchApplication("com.example", options: ApplicationLaunchOptions())
        }
        _ = try await connection.performInput(tap())
        #expect(await runner.inputs.count == 1)
        #expect(await runner.perceptions == 0)

        await shell.setKeyguard(unlockedKeyguard)
        await runner.pushScreenChange()
        _ = await changes.next()
        #expect(await connection.deviceLockState() == .unlocked)
        #expect(try await connection.reconcileApplicationContext().surface == .application("com.example"))
        _ = try await connection.performInput(try elementTap())
        #expect(await runner.inputs.count == 2)
        _ = await connection.shutdown()
    }

    @Test("A push that arrives during a keyguard read is never lost: one more read follows it")
    func pushDuringReadReadsAgain() async throws {
        let shell = DeviceShell()
        await shell.setKeyguard(lockedKeyguard)
        let connection = try makeConnection(shell: shell)
        let runner = FakeRunner()
        await connection.activateRunner(runner)
        while !(await runner.isSubscribed) { await Task.yield() }
        #expect(await connection.deviceLockState() == .locked)
        let readsBefore = await shell.keyguardReads

        var changes = try await connection.deviceLockChanges().makeAsyncIterator()
        // The read the first push starts parks mid-flight, seeing the keyguard still up (the unlock
        // animation); the unlock's own push lands while it is parked.
        await shell.holdReads(true)
        await runner.pushScreenChange()
        while !(await shell.isReadParked) { await Task.yield() }
        await shell.setKeyguard(unlockedKeyguard)
        await runner.pushScreenChange()
        await shell.holdReads(false)
        await shell.releaseRead()

        // The parked read answers locked (no change); the trailing push reads once more: unlocked.
        _ = await changes.next()
        #expect(await connection.deviceLockState() == .unlocked)
        #expect(await shell.keyguardReads == readsBefore + 2)
        _ = await connection.shutdown()
    }

    @Test("A swipe keyguard going away over an unlocked device is a signal too")
    func swipeKeyguardSignals() async throws {
        let shell = DeviceShell()
        await shell.setKeyguard(unlockedKeyguard)
        let connection = try makeConnection(shell: shell)
        let runner = FakeRunner()
        await connection.activateRunner(runner)
        while !(await runner.isSubscribed) { await Task.yield() }
        var changes = try await connection.deviceLockChanges().makeAsyncIterator()
        let swipe = unlockedKeyguard.replacingOccurrences(of: "isKeyguardShowing=false", with: "isKeyguardShowing=true")
        await shell.setKeyguard(swipe)
        await runner.pushScreenChange()
        // Returns only if the keyguard coming up notified the lock observers.
        #expect(await changes.next() != nil)
        _ = await connection.shutdown()
    }

    @Test("Before the first unlock after a boot there is no Runner: locked, then unlocking, then the keyguard's")
    func firstUnlockAfterBoot() async throws {
        let shell = DeviceShell()
        let hub = ControlRecordingHub()
        let connection = try makeConnection(shell: shell, streamHub: hub)
        #expect(await connection.deviceLockState() == .locked)
        // No Runner yet: a touch goes through the mirror's control socket (scrcpy), down then up
        // in the encoded frame's pixels; the PIN's keys go through adb.
        _ = try await connection.performInput(tap())
        #expect(hub.messages.count == 2)
        #expect(hub.messages.allSatisfy { $0.count == 32 && $0.first == 2 })
        _ = try await connection.performInput(
            PlatformInputActionRequest(actionID: "p", action: .physical(.typeFocused(text: "2580")))
        )
        #expect(await shell.socketCommands == ["input text '2580'"])
        try await connection.ping()

        var changes = try await connection.deviceLockChanges().makeAsyncIterator()
        await connection.beginUnlocking()
        _ = await changes.next()
        #expect(await connection.deviceLockState() == .unlocking)
        await #expect(throws: TrailError.deviceUnlocking(capability: "perception")) {
            _ = try await connection.capturePerception(PerceptionRequest(applicationID: "com.example"))
        }

        await connection.activateRunner(FakeRunner())
        _ = await changes.next()
        #expect(await connection.deviceLockState() == .unlocked)
        #expect(await shell.keyguardReads == 1)
        _ = await connection.shutdown()
    }

    @Test("Before the Runner the mirror's touches go through scrcpy; a device captures protected screens black")
    func mirrorBeforeRunner() async throws {
        let hub = ControlRecordingHub()
        let connection = try makeConnection(shell: DeviceShell(), streamHub: hub)
        #expect(connection.captureShowsProtectedScreens == false)
        try await connection.performInteractivePointer(
            try InteractivePointerEvent(gestureID: "g", sequence: 1, phase: .began, point: try NormalizedPoint(x: 0.25, y: 0.75))
        )
        try await connection.performInteractivePointer(
            try InteractivePointerEvent(gestureID: "g", sequence: 2, phase: .ended, point: try NormalizedPoint(x: 0.25, y: 0.75))
        )
        // MotionEvent DOWN then UP at (180, 1200) of the 720×1600 frame.
        #expect(hub.messages.map { $0[1] } == [0, 1])
        #expect(hub.messages.allSatisfy { $0[10 ..< 14] == Data([0, 0, 0, 180]) })
        #expect(hub.messages.allSatisfy { $0[14 ..< 18] == Data([0, 0, 0x04, 0xB0]) })
        _ = await connection.shutdown()
    }

    @Test("A finger that joins a Runner gesture cancels the Runner's finger and continues on scrcpy, one pointer id per finger")
    func fingerJoinsRunnerGesture() async throws {
        let hub = ControlRecordingHub()
        let runner = FakeRunner()
        let connection = try makeConnection(shell: DeviceShell(), streamHub: hub)
        await connection.activateRunner(runner)

        try await connection.performInteractivePointer(pointerFrame("g", 1, [(0, .began, 0.25, 0.75)]))
        try await connection.performInteractivePointer(pointerFrame("g", 2, [(0, .moved, 0.30, 0.70)]))
        #expect(await runner.pointerEvents.count == 2)
        #expect(hub.messages.isEmpty)

        // The second finger comes down: the Runner's finger is cancelled where it was, and both
        // fingers begin on scrcpy.
        try await connection.performInteractivePointer(
            pointerFrame("g", 3, [(0, .moved, 0.31, 0.69), (1, .began, 0.60, 0.40)])
        )
        let runnerEvents = await runner.pointerEvents
        #expect(runnerEvents.count == 3)
        #expect(runnerEvents[2].contacts.map(\.phase) == [.cancelled])
        #expect(runnerEvents[2].contacts.map(\.id) == [0])
        let lastRunnerPoint = try NormalizedPoint(x: 0.30, y: 0.70)
        #expect(runnerEvents[2].point == lastRunnerPoint)
        #expect(hub.messages.map { $0[1] } == [0, 0])
        #expect(hub.messages.map { $0[9] } == [0, 1])

        // The gesture stays on scrcpy: finger 0 lifts while finger 1 goes on, then it lifts.
        try await connection.performInteractivePointer(
            pointerFrame("g", 4, [(0, .moved, 0.32, 0.68), (1, .moved, 0.61, 0.41)])
        )
        try await connection.performInteractivePointer(
            pointerFrame("g", 5, [(0, .ended, 0.32, 0.68), (1, .moved, 0.62, 0.42)])
        )
        try await connection.performInteractivePointer(pointerFrame("g", 6, [(1, .ended, 0.62, 0.42)]))
        #expect(await runner.pointerEvents.count == 3)
        // Moves go first in a frame; the lifts follow.
        #expect(hub.messages.map { $0[1] } == [0, 0, 2, 2, 2, 1, 1])
        #expect(hub.messages.map { $0[9] } == [0, 1, 0, 1, 1, 0, 1])
        _ = await connection.shutdown()
    }

    @Test("A gesture that begins with two fingers goes to scrcpy; a cancelled stroke is one ACTION_CANCEL")
    func twoFingerGestureOnScrcpy() async throws {
        let hub = ControlRecordingHub()
        let runner = FakeRunner()
        let connection = try makeConnection(shell: DeviceShell(), streamHub: hub)
        await connection.activateRunner(runner)

        try await connection.performInteractivePointer(
            pointerFrame("g", 1, [(0, .began, 0.3, 0.5), (1, .began, 0.6, 0.5)])
        )
        try await connection.performInteractivePointer(
            pointerFrame("g", 2, [(0, .cancelled, 0.3, 0.5), (1, .cancelled, 0.6, 0.5)])
        )
        #expect(await runner.pointerEvents.isEmpty)
        #expect(hub.messages.map { $0[1] } == [0, 0, 3])
        // The next gesture is free to start on the Runner again.
        try await connection.performInteractivePointer(pointerFrame("h", 1, [(0, .began, 0.5, 0.5)]))
        #expect(await runner.pointerEvents.count == 1)
        _ = await connection.shutdown()
    }

    // Regression test for https://github.com/ailtonvivaz/trail/issues/85
    @Test("With TalkBack exploring by touch, every finger goes to Trail's touch screen and none is injected past the reader")
    func talkBackFingersOnTouchScreen() async throws {
        let shell = DeviceShell()
        await shell.turnTalkBackOn()
        let hub = ControlRecordingHub()
        let runner = FakeRunner()
        let connection = try makeConnection(shell: shell, streamHub: hub)
        await connection.activateRunner(runner)

        let result = try await connection.performInput(tap())
        #expect(result.touches.count == 1)
        try await connection.performInteractivePointer(pointerFrame("g", 1, [(0, .began, 0.3, 0.5)]))
        try await connection.performInteractivePointer(pointerFrame("g", 2, [(0, .moved, 0.6, 0.5)]))
        try await connection.performInteractivePointer(pointerFrame("g", 3, [(0, .ended, 0.6, 0.5)]))

        #expect(await runner.pointerEvents.isEmpty)
        // The touch screen once, the tap's down and up, then the gesture's three frames.
        #expect(hub.messages.map(\.first) == [12, 13, 13, 13, 13, 13])
        #expect(hub.messages.dropFirst().map { $0[5] } == [1, 0, 1, 1, 0])
        _ = await connection.shutdown()
    }

    @Test("Shutdown lifts a finger still down on Trail's touch screen")
    func shutdownLiftsTouchScreenFinger() async throws {
        let shell = DeviceShell()
        await shell.turnTalkBackOn()
        let hub = ControlRecordingHub()
        let connection = try makeConnection(shell: shell, streamHub: hub)
        await connection.activateRunner(FakeRunner())
        try await connection.performInteractivePointer(pointerFrame("g", 1, [(0, .began, 0.3, 0.5)]))
        _ = await connection.shutdown()
        #expect(hub.messages.dropFirst().map { $0[5] } == [1, 0])
    }

    @Test("Shutdown lifts every finger still down on scrcpy")
    func shutdownLiftsFingers() async throws {
        let hub = ControlRecordingHub()
        let connection = try makeConnection(shell: DeviceShell(), streamHub: hub)
        try await connection.performInteractivePointer(
            pointerFrame("g", 1, [(0, .began, 0.3, 0.5), (3, .began, 0.6, 0.5)])
        )
        _ = await connection.shutdown()
        #expect(hub.messages.map { $0[1] } == [0, 0, 1, 1])
        #expect(hub.messages.map { $0[9] } == [0, 3, 0, 3])
    }

    @Test("Without a mirror the stream, the visual observation and touches before the Runner are unavailable")
    func noMirror() async throws {
        let connection = try makeConnection(shell: DeviceShell())
        await #expect(throws: TrailError.self) { _ = try await connection.openScreenStream() }
        do {
            _ = try await connection.performInput(tap())
            Issue.record("A touch before the Runner needs the mirror's control socket.")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
        }
        _ = await connection.shutdown()
    }

    @Test("A Runner that cannot start after the unlock fails the Session's ping")
    func failedRunner() async throws {
        let connection = try makeConnection(shell: DeviceShell())
        await connection.beginUnlocking()
        await connection.failRunner(TrailError(code: .runnerUnavailable, message: "no runner"))
        await #expect(throws: TrailError.self) { try await connection.ping() }
        _ = await connection.shutdown()
    }

    @Test("The PIN goes to the lock screen through adb keys when the Runner cannot type there")
    func pinOnLockScreen() async throws {
        let shell = DeviceShell()
        await shell.setKeyguard(lockedKeyguard)
        let connection = try makeConnection(shell: shell)
        let runner = FakeRunner()
        await runner.setRefusesTyping(true)
        await connection.activateRunner(runner)
        #expect(await connection.deviceLockState() == .locked)

        _ = try await connection.performInput(
            PlatformInputActionRequest(actionID: "p", action: .physical(.typeFocused(text: "1234")))
        )
        _ = try await connection.performInput(
            PlatformInputActionRequest(actionID: "r", action: .physical(.pressKey(.return)))
        )
        #expect(await shell.socketCommands == ["input text '1234'"])
        #expect(await runner.inputs.count == 1)

        // Unlocked, a refused typing stays the Runner's answer: adb never types into an app.
        await shell.setKeyguard(unlockedKeyguard)
        await connection.refreshKeyguard()
        await #expect(throws: TrailError.self) {
            _ = try await connection.performInput(
                PlatformInputActionRequest(actionID: "q", action: .physical(.typeFocused(text: "1234")))
            )
        }
        #expect(await shell.socketCommands.count == 1)
        _ = await connection.shutdown()
    }

    @Test("Lock screen typing is quoted for the device shell, spaces as %s")
    func lockScreenQuoting() {
        #expect(AndroidLockScreenKeys.shellCommand(for: .typeFocused(text: "a b'c")) == "input text 'a%sb'\\''c'")
        #expect(AndroidLockScreenKeys.shellCommand(for: .typeFocused(text: "é")) == nil)
        // `input text` reads `%s` as a space: a credential with `%` would be typed wrong.
        #expect(AndroidLockScreenKeys.shellCommand(for: .typeFocused(text: "ab%sc")) == nil)
        #expect(AndroidLockScreenKeys.shellCommand(for: .pressKey(.deleteBackward)) == "input keyevent 67")
        // `input keyevent` carries no meta state: a chord is never sent that way.
        #expect(AndroidLockScreenKeys.shellCommand(for: .pressKey(.return, modifiers: [.shift])) == nil)
    }

    @Test("A key with modifiers is scrcpy messages: modifier edges around the key, meta state growing and shrinking")
    func scrcpyKeyChord() {
        typealias Message = AndroidScrcpyControlMessage
        #expect(AndroidScrcpyInputDriver.keyMessages(for: .return, modifiers: []) == [
            .keycode(action: .down, keycode: .enter),
            .keycode(action: .up, keycode: .enter),
        ])
        let shiftMeta = Message.MetaState.shift
        let both = Message.MetaState.shift | Message.MetaState.meta
        #expect(AndroidScrcpyInputDriver.keyMessages(for: .return, modifiers: [.command, .shift]) == [
            .keycode(action: .down, keycode: .shiftLeft, metaState: shiftMeta),
            .keycode(action: .down, keycode: .metaLeft, metaState: both),
            .keycode(action: .down, keycode: .enter, metaState: both),
            .keycode(action: .up, keycode: .enter, metaState: both),
            .keycode(action: .up, keycode: .metaLeft, metaState: shiftMeta),
            .keycode(action: .up, keycode: .shiftLeft, metaState: 0),
        ])
    }

    @Test("A Runner that drops with its cable says device_disconnected, not runner_unavailable")
    func cableOutIsDisconnected() async throws {
        let lost = Mutex(false)
        let connection = try makeConnection(shell: DeviceShell(), routeLost: { lost.withLock { $0 } })
        let runner = FakeRunner()
        await connection.activateRunner(runner)
        await runner.closeSocket()

        // Route still listed (the Runner died on its own): the Runner's error stays.
        do {
            try await connection.ping()
            Issue.record("ping should fail")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
        }

        lost.withLock { $0 = true }
        for operation in ["ping", "input"] {
            do {
                if operation == "ping" {
                    try await connection.ping()
                } else {
                    _ = try await connection.performInput(tap())
                }
                Issue.record("\(operation) should fail")
            } catch let error as TrailError {
                #expect(error.code == .deviceNotReady)
                #expect(error.details.contains(.init(key: "reason", value: "device_disconnected")))
            }
        }
        _ = await connection.shutdown()
    }

    @Test("An ordinary failure answers at once; the route is asked only when the transport may be gone")
    func ordinaryFailureSkipsRouteCheck() async throws {
        let checks = Mutex(0)
        let connection = try makeConnection(
            shell: DeviceShell(),
            routeLost: { checks.withLock { $0 += 1 }; return true }
        )
        let runner = FakeRunner()
        await connection.activateRunner(runner)
        await runner.failInputs(with: TrailError(code: .targetNotActionable, message: "covered"))
        do {
            _ = try await connection.performInput(tap())
            Issue.record("input should fail")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
        }
        #expect(checks.withLock { $0 } == 0)
        _ = await connection.shutdown()
    }

    @Test("A tap without outcome when the cable goes stays action_outcome_unknown, never retryable")
    func outcomeUnknownKeepsItsCode() async throws {
        let connection = try makeConnection(shell: DeviceShell(), routeLost: { true })
        let runner = FakeRunner()
        await connection.activateRunner(runner)
        await runner.failInputs(with: TrailError(code: .actionOutcomeUnknown, message: "no answer", retryable: false))
        do {
            _ = try await connection.performInput(tap())
            Issue.record("input should fail")
        } catch let error as TrailError {
            #expect(error.code == .actionOutcomeUnknown)
            #expect(!error.retryable)
            #expect(error.isDeviceDisconnection)
        }
        _ = await connection.shutdown()
    }

    @Test("Shutdown asks lock observers to read once more before the signal ends")
    func shutdownSignalsLockObservers() async throws {
        let connection = try makeConnection(shell: DeviceShell())
        await connection.activateRunner(FakeRunner())
        var changes = try await connection.deviceLockChanges().makeAsyncIterator()
        _ = await connection.shutdown()
        #expect(await changes.next() != nil)
        #expect(await changes.next() == nil)
    }

    @Test("Shake has no channel on a physical device")
    func physicalUnsupported() async throws {
        let connection = try makeConnection(shell: DeviceShell())
        await connection.activateRunner(FakeRunner())
        do {
            _ = try await connection.performInput(
                PlatformInputActionRequest(actionID: "s", action: .physical(.shake))
            )
            Issue.record("shake should be refused")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains(.init(key: "reason", value: "physical_unsupported")))
        }
        _ = await connection.shutdown()
    }

    @Test("Hardware buttons dispatch adb keyevent for short and long presses, even while locked")
    func hardwareButtonsViaADBKeyevent() async throws {
        let shell = DeviceShell()
        let clock = FakeRuntimeClock(now: 1_000_000_000)
        // Starts locked (no Runner): hardware buttons still work.
        let connection = try makeConnection(shell: shell, clock: clock)

        _ = try await connection.performInput(
            PlatformInputActionRequest(
                actionID: "b1",
                action: .physical(.pressButton(.volumeUp, hold: try InputDuration(milliseconds: 100)))
            )
        )
        _ = try await connection.performInput(
            PlatformInputActionRequest(
                actionID: "b2",
                action: .physical(.pressButton(.power, hold: try InputDuration(milliseconds: 600)))
            )
        )
        _ = try await connection.performInput(
            PlatformInputActionRequest(
                actionID: "b3",
                action: .physical(.pressButton(.cameraControl, hold: try InputDuration(milliseconds: 100)))
            )
        )

        // Live down/up edges measure elapsed hold duration: < 500 ms is short, >= 500 ms is --longpress.
        try await connection.performHardwareButton(.volumeDown, phase: .down)
        clock.advance(by: 120_000_000)
        try await connection.performHardwareButton(.volumeDown, phase: .up)

        try await connection.performHardwareButton(.power, phase: .down)
        clock.advance(by: 550_000_000)
        try await connection.performHardwareButton(.power, phase: .up)

        #expect(await shell.socketCommands == [
            "input keyevent 24",
            "input keyevent --longpress 26",
            "input keyevent 27",
            "input keyevent 25",
            "input keyevent --longpress 26",
        ])

        // Android has no Action button: refused as inputUnsupported on both input paths.
        do {
            try await connection.performHardwareButton(.action, phase: .down)
            Issue.record("action button should be refused")
        } catch let error as TrailError {
            #expect(error.code == .inputUnsupported)
        }
        do {
            _ = try await connection.performInput(
                PlatformInputActionRequest(
                    actionID: "b4",
                    action: .physical(.pressButton(.action, hold: try InputDuration(milliseconds: 100)))
                )
            )
            Issue.record("action button should be refused")
        } catch let error as TrailError {
            #expect(error.code == .inputUnsupported)
        }
        _ = await connection.shutdown()
    }
}
