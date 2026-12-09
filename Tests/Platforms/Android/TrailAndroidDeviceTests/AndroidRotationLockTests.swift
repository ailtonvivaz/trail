import Foundation
import Testing
import TrailAndroidShared
import TrailRuntime

@testable import TrailAndroidDevice

/// Answers the adb shell reads and writes of the rotation lock like the window manager of the
/// moto g54: `cmd window user-rotation` prints `free` or `lock N`.
actor RotationShell: AndroidCommandExecuting {
    private(set) var mode: String
    private(set) var commands: [[String]] = []
    var accelerometer: String
    var userRotation: String
    /// `Surface.ROTATION_*` of the default display (the interface as drawn now).
    var displayRotation: Int

    init(mode: String = "free", accelerometer: String = "1", userRotation: String = "0", displayRotation: Int = 1) {
        self.mode = mode
        self.accelerometer = accelerometer
        self.userRotation = userRotation
        self.displayRotation = displayRotation
    }

    func setMode(_ value: String) { mode = value }
    func writes() -> [[String]] { commands.filter { $0.contains("free") || $0.contains("lock") } }

    func run(_ command: AndroidCommand, timeoutNanoseconds _: UInt64) async throws -> AndroidCommandResult {
        let words = Array(command.arguments.drop { $0 != "shell" }.dropFirst())
        commands.append(words)
        var output = ""
        if words.starts(with: ["cmd", "window", "user-rotation"]) {
            if words.count >= 4, words[3] == "free" {
                mode = "free"
            } else if words.count >= 5, words[3] == "lock" {
                mode = "lock \(words[4])"
            } else {
                output = mode + "\n"
            }
        } else if words == ["settings", "get", "system", "accelerometer_rotation"] {
            output = accelerometer + "\n"
        } else if words == ["settings", "get", "system", "user_rotation"] {
            output = userRotation + "\n"
        } else if words == ["dumpsys", "display"] {
            output = "  mBaseDisplayInfo=DisplayInfo{\"Built-in Screen\", displayId 0, real 1080 x 2400, rotation \(displayRotation), density 400 (400 x 400)}\n"
        } else if words == ["getprop", "sys.boot_completed"] {
            output = "1\n"
        }
        return AndroidCommandResult(termination: .exited(0), standardOutput: output, standardError: "")
    }
}

private func makeRotation(shell: RotationShell) -> (rotation: AndroidInterfaceRotation, journal: URL) {
    let journal = FileManager.default.temporaryDirectory
        .appendingPathComponent("rotation-lock-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("device.json")
    return (AndroidInterfaceRotation(journal: journal, adbPath: "adb", transportID: "7", executor: shell), journal)
}

@Suite("Android rotation lock", .timeLimit(.minutes(1)))
struct AndroidRotationLockTests {
    @Test("Parses what `cmd window user-rotation` prints")
    func parsesUserRotation() {
        #expect(AndroidInterfaceRotation.parse(userRotation: "free\n") == .some(nil))
        #expect(AndroidInterfaceRotation.parse(userRotation: "lock 0") == .some(0))
        #expect(AndroidInterfaceRotation.parse(userRotation: "lock 3\n") == .some(3))
        #expect(AndroidInterfaceRotation.parse(userRotation: "lock 4") == nil)
        #expect(AndroidInterfaceRotation.parse(userRotation: "lock") == nil)
        #expect(AndroidInterfaceRotation.parse(userRotation: "") == nil)
        #expect(AndroidInterfaceRotation.parse(userRotation: "Error: unknown command") == nil)
    }

    @Test("Reads automatic and locked; changedByTrail is the journal")
    func readsState() async throws {
        let shell = RotationShell()
        let (rotation, journal) = makeRotation(shell: shell)
        #expect(try await rotation.state() == DeviceRotationLock(automatic: true, changedByTrail: false, lockedTurns: nil))

        // A lock the user (or an app) made is the device's, not Trail's.
        await shell.setMode("lock 2")
        #expect(try await rotation.state() == DeviceRotationLock(automatic: false, changedByTrail: false, lockedTurns: 2))

        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: journal)
        #expect(try await rotation.state().changedByTrail)
    }

    @Test("An unreadable answer is an error, never a guess")
    func unreadableState() async throws {
        let shell = RotationShell(mode: "unexpected")
        let (rotation, _) = makeRotation(shell: shell)
        await #expect(throws: TrailError.self) { _ = try await rotation.state() }
    }

    @Test("Locking journals the user's settings first and holds the rotation the interface has")
    func locksAtCurrentRotation() async throws {
        let shell = RotationShell(accelerometer: "1", userRotation: "null", displayRotation: 3)
        let (rotation, journal) = makeRotation(shell: shell)

        try await rotation.setAutomatic(false)

        #expect(FileManager.default.fileExists(atPath: journal.path))
        #expect(await shell.writes() == [["cmd", "window", "user-rotation", "lock", "3"]])
        #expect(try await rotation.state() == DeviceRotationLock(automatic: false, changedByTrail: true, lockedTurns: 3))
    }

    @Test("Turning it automatic settles the restoration Trail owed: the journal is dropped")
    func automaticDropsJournal() async throws {
        let shell = RotationShell(userRotation: "2")
        let (rotation, journal) = makeRotation(shell: shell)
        try await rotation.setAutomatic(false)
        #expect(FileManager.default.fileExists(atPath: journal.path))

        try await rotation.setAutomatic(true)

        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(try await rotation.state() == DeviceRotationLock(automatic: true, changedByTrail: false, lockedTurns: nil))
        // Ending the Session now restores nothing: the user chose.
        try await rotation.restore()
        #expect(await shell.writes().filter { $0.contains("free") }.count == 1)
    }

    @Test("A device already locked is left as it is: no write, no journal")
    func alreadyLocked() async throws {
        let shell = RotationShell(mode: "lock 1")
        let (rotation, journal) = makeRotation(shell: shell)

        try await rotation.setAutomatic(false)

        #expect(await shell.writes().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(try await rotation.state() == DeviceRotationLock(automatic: false, changedByTrail: false, lockedTurns: 1))
    }

    @Test("Automatic with no journal is a plain `free` that keeps the user's lock out")
    func automaticWithoutJournal() async throws {
        let shell = RotationShell(mode: "lock 1")
        let (rotation, journal) = makeRotation(shell: shell)

        try await rotation.setAutomatic(true)

        #expect(await shell.writes() == [["cmd", "window", "user-rotation", "free"]])
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        #expect(try await rotation.state().automatic)
    }

    @Test("The Trail lock from turning the device is the same journal the lock reads")
    func turningTheDeviceLocks() async throws {
        let shell = RotationShell()
        let (rotation, _) = makeRotation(shell: shell)

        try await rotation.set(.landscapeLeft)

        #expect(try await rotation.state() == DeviceRotationLock(automatic: false, changedByTrail: true, lockedTurns: 1))
        // Ending the Session gives the user's own automatic rotation back.
        try await rotation.restore()
        #expect(try await rotation.state() == DeviceRotationLock(automatic: true, changedByTrail: false, lockedTurns: nil))
    }
}

@Suite("Android device rotation lock signal", .timeLimit(.minutes(1)))
struct AndroidDeviceRotationLockSignalTests {
    @Test("Before the Runner there is no signal: the observer reads on the locked-Runner poll exception")
    func noSignalBeforeRunner() async throws {
        let (connection, _, _) = try Self.make()
        await #expect(throws: TrailError.deviceLocked(capability: "rotation lock changes")) {
            _ = try await connection.rotationLockChanges()
        }
        // The read itself is over adb and answers without the Runner.
        #expect(try await connection.rotationLock().automatic)
        _ = await connection.shutdown()
    }

    @Test("The Runner's settings push and Trail's own change signal the subscribers; a push that ends finishes them")
    func signals() async throws {
        let (connection, runner, _) = try Self.make()
        await connection.activateRunner(runner)
        while !(await runner.isSubscribedToSettings) { await Task.yield() }
        var changes = try await connection.rotationLockChanges().makeAsyncIterator()

        await runner.pushSettingsChange()
        #expect(await changes.next() != nil)

        try await connection.setRotationAutomatic(false)
        #expect(await changes.next() != nil)
        #expect(try await connection.rotationLock() == DeviceRotationLock(automatic: false, changedByTrail: true, lockedTurns: 1))

        await runner.endSettingsPush()
        #expect(await changes.next() == nil)
        _ = await connection.shutdown()
    }

    @Test("Ending the Session restores the rotation Trail locked")
    func shutdownRestores() async throws {
        let (connection, _, shell) = try Self.make()
        try await connection.setRotationAutomatic(false)
        #expect(await shell.mode == "lock 1")

        let report = await connection.shutdown()

        #expect(report.failures.isEmpty)
        #expect(await shell.mode == "free")
    }

    private static func make() throws -> (AndroidDeviceSessionConnection, FakeRunner, RotationShell) {
        let shell = RotationShell()
        let (rotation, _) = makeRotation(shell: shell)
        let deviceID = try DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
        let token = GenerationToken(
            daemonBootID: "daemon", deviceID: deviceID, bootIdentity: "boot", ordinal: 1, sessionID: "s"
        )
        let cleanup = AndroidRunnerSessionCleanup(
            adbPath: "adb",
            serial: "TESTSERIAL01",
            token: token,
            processSupervisor: AndroidRunnerProcessSupervisor(commandExecutor: shell),
            state: AndroidRunnerGenerationState(deviceKind: "Android device"),
            timeoutNanoseconds: 1_000_000_000
        )
        let connection = AndroidDeviceSessionConnection(
            connection: nil,
            cleanup: cleanup,
            rotation: rotation,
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
            socketShell: { _, _ in }
        )
        return (connection, FakeRunner(), shell)
    }
}
