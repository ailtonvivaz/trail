import Foundation
import Synchronization
import Testing
import TrailAndroidEmulatorControl
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android Session on a locked device")
struct AndroidLockedSessionConnectionTests {
    @Test("Directed edits never fall back to the emulator keyboard")
    func directedInput() async throws {
        let fixture = try LockedConnectionFixture()
        #expect(fixture.connection.elementGrounding == .runtime)
        let target = try ElementTarget(accessibilityIdentifier: "email", role: .textField)
        let actions: [PlatformInputAction] = [
            .element(.fill(applicationID: "com.example", target: target, text: "A")),
            .element(.type(applicationID: "com.example", target: target, text: "B")),
        ]
        for action in actions {
            await #expect(throws: TrailError.deviceLocked(capability: "elementInput")) {
                _ = try await fixture.connection.performInput(PlatformInputActionRequest(actionID: "locked", action: action))
            }
        }
        await fixture.connection.beginUnlocking()
        await fixture.connection.activateRunner(fixture.raw)
        for action in actions {
            _ = try await fixture.connection.performInput(PlatformInputActionRequest(actionID: "edit", action: action))
        }
        #expect(fixture.raw.actions.withLock { $0 } == actions)
        #expect(fixture.input.events.isEmpty)
        _ = await fixture.connection.shutdown()
    }

    @Test("A locked Session pings over ADB, reads its geometry over ADB and reports the lock")
    func lockedSessionIsUsable() async throws {
        let fixture = try LockedConnectionFixture()
        try await fixture.connection.ping()
        try await fixture.connection.confirmLeaseReadiness()
        #expect(await fixture.connection.deviceLockState() == .locked)
        let geometry = try await fixture.connection.screenGeometry()
        #expect(geometry.pixelSize == (try ScreenPixelSize(width: 1_080, height: 2_400)))
        #expect(geometry.scale == 2.625)
        #expect(await fixture.executor.count(containing: "dumpsys") == 1)
        _ = await fixture.connection.shutdown()
    }

    @Test("What needs the Runner fails with device_locked, retryable, while locked")
    func runnerCapabilitiesSayLocked() async throws {
        let fixture = try LockedConnectionFixture()
        let connection = fixture.connection

        await Self.expectLocked { _ = try await connection.capturePerception(PerceptionRequest(applicationID: "com.example")) }
        await Self.expectLocked { _ = try await connection.readClipboard() }
        await Self.expectLocked {
            _ = try await connection.captureAccessibilityTree(maximumNodeCount: 10, maximumDepth: 10)
        }
        await Self.expectLocked {
            try await connection.launchApplication("com.example", options: ApplicationLaunchOptions())
        }
        await Self.expectLocked {
            _ = try await connection.performInput(PlatformInputActionRequest(
                actionID: "action-1",
                action: .element(.tap(
                    applicationID: "com.example",
                    target: ElementTarget(label: "OK")
                ))
            ))
        }
        // Capability listing stays answerable: the tools are just not ready yet.
        #expect(try await connection.supportsAccessibilityTools() == false)
        #expect(try await connection.supportsClipboardTools() == false)
        _ = await connection.shutdown()
    }

    @Test("The mirror's pointer is injected by the Emulator in the native panel's pixels")
    func pointerGoesToEmulator() async throws {
        let fixture = try LockedConnectionFixture()
        let point = try NormalizedPoint(x: 0.5, y: 0.25)
        for (sequence, phase) in [InteractivePointerPhase.began, .moved, .ended].enumerated() {
            try await fixture.connection.performInteractivePointer(InteractivePointerEvent(
                gestureID: "gesture-1",
                sequence: UInt64(sequence + 1),
                phase: phase,
                point: point
            ))
        }

        #expect(fixture.input.events == [
            .touch(AndroidEmulatorTouch(x: 540, y: 600, pressure: 1)),
            .touch(AndroidEmulatorTouch(x: 540, y: 600, pressure: 1)),
            .touch(AndroidEmulatorTouch(x: 540, y: 600, pressure: 0)),
        ])
        // The native panel and rotation were read once for the whole gesture.
        #expect(await fixture.executor.count(containing: "dumpsys") == 1)
        #expect(fixture.raw.inputCount == 0)
        _ = await fixture.connection.shutdown()
    }

    @Test("With the Runner active, one finger still goes through the Emulator, and a finger that joins stays there")
    func oneFingerAndJoiningFingerStayOnEmulator() async throws {
        let fixture = try LockedConnectionFixture()
        await fixture.connection.activateRunner(fixture.raw)
        let connection = fixture.connection

        try await connection.performInteractivePointer(pointerFrame("g", 1, [(0, .began, 0.5, 0.25)]))
        try await connection.performInteractivePointer(pointerFrame("g", 2, [(0, .moved, 0.5, 0.25)]))
        #expect(fixture.raw.pointerEvents.isEmpty)
        #expect(fixture.input.events == [
            .touch(AndroidEmulatorTouch(x: 540, y: 600, identifier: 0, pressure: 1)),
            .touch(AndroidEmulatorTouch(x: 540, y: 600, identifier: 0, pressure: 1)),
        ])

        try await connection.performInteractivePointer(
            pointerFrame("g", 3, [(0, .moved, 0.5, 0.25), (1, .began, 0.25, 0.5)])
        )
        try await connection.performInteractivePointer(
            pointerFrame("g", 4, [(0, .ended, 0.5, 0.25), (1, .moved, 0.25, 0.5)])
        )
        try await connection.performInteractivePointer(pointerFrame("g", 5, [(1, .ended, 0.25, 0.5)]))
        #expect(fixture.raw.pointerEvents.isEmpty)
        #expect(fixture.input.events.contains(
            .touch(AndroidEmulatorTouch(x: 270, y: 1_200, identifier: 1, pressure: 1))
        ))
        #expect(fixture.input.events.last
            == .touch(AndroidEmulatorTouch(x: 270, y: 1_200, identifier: 1, pressure: 0)))
        _ = await connection.shutdown()
    }

    @Test("Shutdown lifts every finger still down through the Emulator")
    func shutdownLiftsFingers() async throws {
        let fixture = try LockedConnectionFixture()
        try await fixture.connection.performInteractivePointer(
            pointerFrame("g", 1, [(2, .began, 0.5, 0.25), (4, .began, 0.25, 0.5)])
        )
        _ = await fixture.connection.shutdown()
        #expect(fixture.input.events.suffix(2) == [
            .touch(AndroidEmulatorTouch(x: 540, y: 600, identifier: 2, pressure: 0)),
            .touch(AndroidEmulatorTouch(x: 270, y: 1_200, identifier: 4, pressure: 0)),
        ])
    }

    @Test("Taps, typed text and system buttons are injected by the Emulator while locked")
    func finiteInputGoesToEmulator() async throws {
        let fixture = try LockedConnectionFixture()
        let actions: [PhysicalInputAction] = [
            .tap(point: try NormalizedPoint(x: 0, y: 1)),
            .typeFocused(text: "1111"),
            .pressKey(.return),
            .home,
            .back(bestEffort: false),
            .appSwitcher,
        ]
        for (index, action) in actions.enumerated() {
            _ = try await fixture.connection.performInput(PlatformInputActionRequest(
                actionID: "action-\(index)",
                action: .physical(action)
            ))
        }

        #expect(fixture.input.events == [
            .touch(AndroidEmulatorTouch(x: 0, y: 2_399, pressure: 1)),
            .touch(AndroidEmulatorTouch(x: 0, y: 2_399, pressure: 0)),
            .key(.text("1111")),
            .key(.press("Enter")),
            .key(.press("GoHome")),
            .key(.press("GoBack")),
            .key(.press("AppSwitch")),
        ])
        #expect(fixture.raw.inputCount == 0)
        _ = await fixture.connection.shutdown()
    }

    @Test("A touch injected by the Emulator reports the touch it made; a key reports none")
    func emulatorTouchIsReported() async throws {
        let fixture = try LockedConnectionFixture()
        let point = try NormalizedPoint(x: 0.25, y: 0.5)
        let tap = try await fixture.connection.performInput(PlatformInputActionRequest(
            actionID: "action-tap",
            action: .physical(.doubleTap(point: point))
        ))
        let key = try await fixture.connection.performInput(PlatformInputActionRequest(
            actionID: "action-key",
            action: .physical(.pressKey(.return))
        ))

        #expect(tap.touches == [.doubleTap(at: point)])
        #expect(key.touches.isEmpty)
        _ = await fixture.connection.shutdown()
    }

    @Test("Once the Runner is ready, geometry and perception move to it; the live pointer stays on the Emulator")
    func runnerTakesOverAfterUnlock() async throws {
        let fixture = try LockedConnectionFixture()
        await fixture.connection.beginUnlocking()
        #expect(await fixture.connection.deviceLockState() == .unlocking)
        await Self.expectReason("device_unlocking") {
            _ = try await fixture.connection.capturePerception(PerceptionRequest(applicationID: "com.example"))
        }

        await fixture.connection.activateRunner(fixture.raw)
        #expect(await fixture.connection.deviceLockState() == .unlocked)
        try await fixture.connection.performInteractivePointer(InteractivePointerEvent(
            gestureID: "gesture-2",
            sequence: 1,
            phase: .began,
            point: try NormalizedPoint(x: 0.5, y: 0.5)
        ))
        _ = try await fixture.connection.capturePerception(PerceptionRequest(applicationID: "com.example"))
        _ = try await fixture.connection.screenGeometry()
        try await fixture.connection.ping()

        // The live pointer stays on the Emulator even with the Runner ready; perception and ping move.
        #expect(fixture.input.events == [
            .touch(AndroidEmulatorTouch(x: 540, y: 1_200, pressure: 1)),
        ])
        #expect(fixture.raw.inputCount == 0)
        #expect(fixture.raw.perceptionCount == 1)
        #expect(fixture.raw.pingCount == 1)
        _ = await fixture.connection.shutdown()
    }

    @Test("A Runner that failed after the unlock fails the Session's ping")
    func failedRunnerFailsPing() async throws {
        let fixture = try LockedConnectionFixture()
        await fixture.connection.beginUnlocking()
        await fixture.connection.failRunner(TrailError(
            code: .runnerUnavailable,
            message: "Injected launch failure.",
            retryable: true
        ))
        await #expect(throws: TrailError.self) { try await fixture.connection.ping() }
        await #expect(throws: TrailError.self) { try await fixture.connection.confirmLeaseReadiness() }
        _ = await fixture.connection.shutdown()
    }

    @Test("A restart inside the Session drops the Runner, answers device_restarting while booting, and resumes")
    func restartInsideSession() async throws {
        let fixture = try LockedConnectionFixture()
        let connection = fixture.connection
        #expect(await fixture.cleanup.attachConnection(fixture.raw))
        await connection.activateRunner(fixture.raw)
        let booting = AsyncStream<Void>.makeStream()
        let released = AsyncStream<Void>.makeStream()
        let resumed = Mutex<[String?]>([])
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36"),
            platform: .android,
            environment: .emulator,
            name: "Pixel_API_36",
            runtime: "Android 16",
            observedState: .started,
            bootIdentity: "new-boot",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 2
        )
        await connection.attachRestarter(AndroidSessionRestarter(
            reboot: {
                booting.continuation.yield()
                for await _ in released.stream { break }
                return DeviceRestartResult(device: device, wasStopped: false)
            },
            resumeRunner: { connection, boot in
                resumed.withLock { $0.append(boot) }
                await connection.finishReboot(locked: true)
                return true
            }
        ))

        let restart = Task { try await connection.restartInSession() }
        for await _ in booting.stream { break }
        #expect(fixture.raw.shutdownCount == 1)
        try await connection.ping()
        try await connection.confirmLeaseReadiness()
        await Self.expectReason(TrailError.deviceRestartingReason) {
            _ = try await connection.capturePerception(PerceptionRequest(applicationID: "com.example"))
        }
        await Self.expectReason(TrailError.deviceRestartingReason) {
            try await connection.performInteractivePointer(InteractivePointerEvent(
                gestureID: "gesture-boot",
                sequence: 1,
                phase: .began,
                point: try NormalizedPoint(x: 0.5, y: 0.5)
            ))
        }
        await #expect(throws: TrailError.self) { _ = try await connection.restartInSession() }

        released.continuation.yield()
        let result = try await restart.value
        #expect(result.device.bootIdentity == "new-boot")
        #expect(resumed.withLock { $0 } == ["new-boot"])
        #expect(await connection.deviceLockState() == .locked)
        #expect(fixture.raw.pingCount == 0)
        // The new boot takes a Runner again, as after an unlock.
        await connection.activateRunner(fixture.raw)
        try await connection.ping()
        #expect(fixture.raw.pingCount == 1)
        _ = await connection.shutdown()
    }

    @Test("A restart whose reboot fails leaves the Session failed, so its next ping retires it")
    func failedRestartFailsSession() async throws {
        let fixture = try LockedConnectionFixture()
        await fixture.connection.attachRestarter(AndroidSessionRestarter(
            reboot: { throw TrailError(code: .timeout, message: "Injected boot timeout.", retryable: true) },
            resumeRunner: { _, _ in false }
        ))
        await #expect(throws: TrailError.self) { _ = try await fixture.connection.restartInSession() }
        await #expect(throws: TrailError.self) { try await fixture.connection.ping() }
        _ = await fixture.connection.shutdown()
    }

    private static func expectLocked(_ operation: () async throws -> Void) async {
        await expectReason(TrailError.deviceLockedReason, operation)
    }

    @Test("A TalkBack command on an Emulator without a hardware keyboard fails with the reason, sending no key")
    func talkBackShortcutNeedsHardwareKeyboard() async throws {
        // TalkBack ignores keys from an Emulator without `hw.keyboard`: a chord sent there moves nothing and says
        // nothing, so the command fails with the reason before any key is sent.
        let fixture = try LockedConnectionFixture(hardwareKeyboard: false)
        await #expect(throws: AndroidEmulatorSessionConnection.hardwareKeyboardOff()) {
            try await fixture.connection.sendTalkBackShortcut(.next)
        }
        #expect(fixture.input.events.isEmpty)
    }

    @Test("A TalkBack command on an Emulator with a hardware keyboard is sent as its chord")
    func talkBackShortcutWithHardwareKeyboard() async throws {
        let fixture = try LockedConnectionFixture()
        try await fixture.connection.sendTalkBackShortcut(.next)
        let shortcut = AndroidTalkBackShortcut.next
        #expect(fixture.input.events.contains(.key(.press(shortcut.key))))
    }

    private static func expectReason(_ reason: String, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            Issue.record("Expected the operation to fail with \(reason).")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
            #expect(error.retryable)
            #expect(error.details.contains(.init(key: "reason", value: reason)))
        } catch {
            Issue.record("Unexpected error \(error).")
        }
    }
}

private struct LockedConnectionFixture {
    let cleanup: AndroidRunnerSessionCleanup
    let executor = LockedADBExecutor()
    let hub = LockedFakeHub()
    let raw = LockedFakeRunner()
    let input: LockedFakeEmulatorInput
    let connection: AndroidEmulatorSessionConnection

    init(hardwareKeyboard: Bool = true) throws {
        input = LockedFakeEmulatorInput(hasHardwareKeyboard: hardwareKeyboard)
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_API_36")
        let token = GenerationToken(
            daemonBootID: "daemon-locked",
            deviceID: deviceID,
            bootIdentity: "12345678-1234-4234-8234-123456789abc",
            ordinal: 1,
            sessionID: "session-locked"
        )
        let cleanup = AndroidRunnerSessionCleanup(
            adbPath: "adb",
            serial: "emulator-5554",
            token: token,
            processSupervisor: AndroidRunnerProcessSupervisor(commandExecutor: executor),
            state: AndroidRunnerGenerationState(deviceKind: "Android Emulator"),
            timeoutNanoseconds: 1_000_000_000
        )
        self.cleanup = cleanup
        connection = AndroidEmulatorSessionConnection(
            connection: nil,
            cleanup: cleanup,
            screenshotCapturer: AndroidScreenshotCapturer(),
            adbPath: "adb",
            serial: "emulator-5554",
            screenshotDeadlineNanoseconds: 1_000_000_000,
            streamHub: hub,
            commandExecutor: executor,
            emulatorInput: { [input] in input }
        )
    }
}

/// Records what the locked Session asks the Emulator to inject.
final class LockedFakeEmulatorInput: AndroidEmulatorInputting, Sendable {
    enum Event: Equatable {
        case touch(AndroidEmulatorTouch)
        case key(AndroidEmulatorKey)
    }

    private let state = Mutex<[Event]>([])
    var events: [Event] { state.withLock { $0 } }
    let touchPanel: AndroidEmulatorTouchPanel? = nil
    let hasHardwareKeyboard: Bool

    init(hasHardwareKeyboard: Bool = true) {
        self.hasHardwareKeyboard = hasHardwareKeyboard
    }

    func sendTouch(_ touches: [AndroidEmulatorTouch], display _: Int) async throws {
        state.withLock { $0.append(contentsOf: touches.map(Event.touch)) }
    }

    func sendKey(_ key: AndroidEmulatorKey) async throws {
        state.withLock { $0.append(.key(key)) }
    }
}

actor LockedADBExecutor: AndroidCommandExecuting {
    private(set) var commands: [AndroidCommand] = []
    func count(containing argument: String) -> Int {
        commands.filter { $0.arguments.contains(argument) }.count
    }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        commands.append(command)
        let arguments = command.arguments
        let output: String
        if arguments.contains("dumpsys"), arguments.contains("display") {
            output = """
              mOverrideDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0", real 1080 x 2400, rotation 0, density 420 (420.0 x 420.0) dpi}
            """
        } else if arguments.contains("sys.boot_completed") {
            output = "1\n"
        } else if arguments.contains("pidof") {
            return AndroidCommandResult(termination: .exited(1), standardOutput: "", standardError: "")
        } else {
            output = ""
        }
        return AndroidCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }
}

/// A hub with no stream: the locked Session's input goes over the Emulator's gRPC, never the hub.
final class LockedFakeHub: AndroidScreenStreamHubbing, Sendable {
    private let declared = Mutex<[ScreenGeometry]>([])

    func openScreenStream(geometry: ScreenGeometry) throws -> any PlatformScreenStreamSubscription {
        declared.withLock { $0.append(geometry) }
        throw TrailError(code: .capabilityUnavailable, message: "Fake hub has no stream.")
    }

    func openVisualObservation(geometry _: ScreenGeometry) throws -> any PlatformVisualObservationSubscription {
        throw TrailError(code: .capabilityUnavailable, message: "Fake hub has no visual observation.")
    }

    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }

    func recoverAbsence(guestSerial _: String?) async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }
}

final class LockedFakeRunner: AndroidRunnerSessionCapabilityConnection, AndroidRunnerRecoverableConnection, Sendable {
    private struct Counts {
        var input = 0
        var perception = 0
        var ping = 0
        var shutdown = 0
    }

    private let counts = Mutex(Counts())

    /// Every interactive pointer frame the Runner got (it takes one finger).
    var pointerEvents: [InteractivePointerEvent] { pointers.withLock { $0 } }
    private let pointers = Mutex<[InteractivePointerEvent]>([])

    var inputCount: Int { counts.withLock { $0.input } }
    var perceptionCount: Int { counts.withLock { $0.perception } }
    var pingCount: Int { counts.withLock { $0.ping } }
    var shutdownCount: Int { counts.withLock { $0.shutdown } }

    func ping() async throws { counts.withLock { $0.ping += 1 } }

    func screenGeometry() async throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 1_080 / 2.625, height: 2_400 / 2.625),
            pixelSize: ScreenPixelSize(width: 1_080, height: 2_400),
            scale: 2.625,
            devicePhysicalOrientation: .portrait
        )
    }

    func capturePerception(_ request: PerceptionRequest) async throws -> PlatformPerceptionObservation {
        counts.withLock { $0.perception += 1 }
        let geometry = try await screenGeometry()
        return PlatformPerceptionObservation(
            applicationID: request.applicationID,
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0,
                    parentIndex: nil,
                    role: .application,
                    platformRole: "Application",
                    frameInScreenPoints: geometry.viewportInScreenPoints,
                    enabled: true
                ),
            ]
        )
    }

    let actions = Mutex<[PlatformInputAction]>([])

    func performInput(_ request: PlatformInputActionRequest) async throws -> PlatformActionResult {
        actions.withLock { $0.append(request.action) }
        counts.withLock { $0.input += 1 }
        return PlatformActionResult(resolution: nil, resolutionNanoseconds: 0, dispatchNanoseconds: 1)
    }

    func performInteractivePointer(_ event: InteractivePointerEvent) async throws {
        pointers.withLock { $0.append(event) }
        counts.withLock { $0.input += 1 }
    }

    func shutdown() async -> SessionTeardownReport {
        counts.withLock { $0.shutdown += 1 }
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func recoverAbsence() async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }
}

/// One interactive frame from `(id, phase, x, y)` per finger.
private func pointerFrame(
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

@Suite("Emulator TalkBack keyboard")
struct AndroidEmulatorTalkBackKeyboardTests {
    @Test("Shortcuts share one keyboard, and each releases all its keys")
    func oneKeyboard() async throws {
        let opener = FakePipeOpener()
        let keyboard = Self.keyboard(opener)
        try await keyboard.send(.enhancedFirst)
        try await keyboard.send(.enhancedFirst)

        let pipes = opener.pipes
        #expect(pipes.count == 1)
        let events = try #require(pipes.first).events
        #expect(events.first?["command"] as? String == "register")
        #expect(events.first?["descriptor"] as? [UInt8] == Array(AndroidUHIDKeyboard.reportDescriptor))
        let chord = [
            [9, 0, 0, 0, 0, 0, 0, 0], [9, 0, 80, 0, 0, 0, 0, 0],
            [9, 0, 0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0, 0, 0],
        ]
        #expect(events.compactMap { $0["report"] as? [Int] } == chord + chord)
    }

    @Test("A keyboard that went away is plugged again on the next shortcut")
    func pluggedAgain() async throws {
        let opener = FakePipeOpener()
        let keyboard = Self.keyboard(opener)
        try await keyboard.send(.enhancedNext)
        await keyboard.unplug()
        try await keyboard.send(.enhancedNext)
        #expect(opener.pipes.map(\.ending) == ["closed", nil])
    }

    @Test("A keyboard still being plugged is closed when the Session ends")
    func unplugWhilePlugging() async throws {
        let opener = FakePipeOpener()
        let keyboard = Self.keyboard(opener)
        await keyboard.prepare()
        await keyboard.unplug()
        #expect(opener.pipes.map(\.ending) == ["closed"])
    }

    private static func keyboard(_ opener: FakePipeOpener) -> AndroidEmulatorTalkBackKeyboard {
        AndroidEmulatorTalkBackKeyboard(
            open: { opener.open(AndroidCommand(executable: "adb", arguments: [])) },
            isListed: { true },
            sleep: { _ in }
        )
    }
}

private final class FakePipeOpener: AndroidCommandPipeOpening {
    private let opened = Mutex<[FakeCommandPipe]>([])
    var pipes: [FakeCommandPipe] { opened.withLock { $0 } }

    func open(_: AndroidCommand) -> any AndroidCommandPipe {
        let pipe = FakeCommandPipe()
        opened.withLock { $0.append(pipe) }
        return pipe
    }
}

private final class FakeCommandPipe: AndroidCommandPipe {
    private let state = Mutex<(text: String, ending: String?)>(("", nil))
    var ending: String? { state.withLock { $0.ending } }
    var events: [[String: Any]] {
        state.withLock { $0.text }.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    func write(_ text: String) throws { state.withLock { $0.text += text } }
    func close() async { state.withLock { $0.ending = "closed" } }
}
