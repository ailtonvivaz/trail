import Foundation
import TrailAndroidShared
import TrailRuntime

/// The journal outlives a USB route and the daemon. Only remove it after restoring both settings.
struct AndroidInterfaceRotation: Sendable {
    private struct Settings: Codable {
        let automatic: String
        let rotation: String
    }

    let journal: URL
    let adbPath: String
    let transportID: String
    let executor: any AndroidCommandExecuting

    func set(_ orientation: DevicePhysicalOrientation) async throws {
        let turns: Int = switch try orientation.validatedHeld() {
        case .portrait: 0
        case .landscapeLeft: 1
        case .portraitUpsideDown: 2
        case .landscapeRight: 3
        default: preconditionFailure("Expected a held orientation")
        }
        try await journalOriginalSettings()
        _ = try await shell(["cmd", "window", "user-rotation", "lock", String(turns)])
    }

    /// The device's "rotate automatically" setting as the window manager has it now, and whether
    /// Trail changed it (a journal is waiting to be restored). A host read over adb: it answers
    /// before the Runner exists.
    func state() async throws -> DeviceRotationLock {
        let output = try await shell(["cmd", "window", "user-rotation"])
        guard let lockedTurns: Int? = Self.parse(userRotation: output) else {
            throw failure("Could not read the Android device’s rotation lock.")
        }
        return DeviceRotationLock(
            automatic: lockedTurns == nil,
            changedByTrail: FileManager.default.fileExists(atPath: journal.path),
            lockedTurns: lockedTurns
        )
    }

    /// `true` gives the rotation back to the sensor (`free`). If Trail had changed the setting, the
    /// user choosing automatic rotation settles that debt: the journal is dropped, so ending the
    /// Session does not lock the device again at what the user had before Trail.
    /// `false` locks the interface at the rotation it has now, journaling the user's settings
    /// first; a device already locked (by the user or by Trail) is left as it is.
    func setAutomatic(_ automatic: Bool) async throws {
        if automatic {
            _ = try await shell(["cmd", "window", "user-rotation", "free"])
            guard try await state().automatic else {
                throw failure("Android did not turn automatic rotation on.")
            }
            if FileManager.default.fileExists(atPath: journal.path) {
                try FileManager.default.removeItem(at: journal)
            }
            return
        }
        guard try await state().automatic else { return }
        let turns = try await currentTurns()
        try await journalOriginalSettings()
        _ = try await shell(["cmd", "window", "user-rotation", "lock", String(turns)])
        guard try await state().lockedTurns == turns else {
            throw failure("Android did not lock the rotation.")
        }
    }

    /// What `cmd window user-rotation` prints: `free` is `.some(nil)`, `lock N` (N a
    /// `Surface.ROTATION_*`, 0...3) is `.some(N)`, anything else is `nil`.
    static func parse(userRotation output: String) -> Int?? {
        let words = output.split(whereSeparator: \.isWhitespace)
        if words == ["free"] { return .some(nil) }
        guard words.count == 2, words[0] == "lock", let turns = Int(words[1]), (0 ... 3).contains(turns) else {
            return nil
        }
        return .some(turns)
    }

    /// The turn the interface has now (`Surface.ROTATION_*` of the default display).
    private func currentTurns() async throws -> Int {
        let display = try await shell(["dumpsys", "display"], outputLimitBytes: 4 * 1_024 * 1_024)
        guard let turns = AndroidDisplayGeometryReader.surfaceRotation(fromDumpsysDisplay: display) else {
            throw failure("Could not read the Android device’s current rotation.")
        }
        return turns
    }

    /// The first change Trail makes writes the user's own settings to the journal; later changes
    /// keep that record.
    private func journalOriginalSettings() async throws {
        guard !FileManager.default.fileExists(atPath: journal.path) else { return }
        let automatic = try await shell(["settings", "get", "system", "accelerometer_rotation"])
        let rotation = try await shell(["settings", "get", "system", "user_rotation"])
        guard ["null", "0", "1"].contains(automatic),
              ["null", "0", "1", "2", "3"].contains(rotation)
        else { throw failure("Could not read the Android device’s rotation settings.") }
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Settings(automatic: automatic, rotation: rotation)).write(to: journal, options: .atomic)
    }

    /// Hands the rotation back through the window manager that took it (`user-rotation`),
    /// read back from it: automatic rotation on again, or the user's own lock. The settings
    /// keys are the window manager's to keep; writing them directly raced it on the moto g54.
    func restore() async throws {
        guard FileManager.default.fileExists(atPath: journal.path) else { return }
        let settings = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: journal))
        let expected: String
        if settings.automatic == "1" {
            _ = try await shell(["cmd", "window", "user-rotation", "free"])
            expected = "free"
        } else {
            let turns = settings.rotation == "null" ? "0" : settings.rotation
            _ = try await shell(["cmd", "window", "user-rotation", "lock", turns])
            expected = "lock \(turns)"
        }
        let restored = try await shell(["cmd", "window", "user-rotation"])
        guard restored == expected else {
            throw failure("Android did not restore the original rotation setting.")
        }
        try FileManager.default.removeItem(at: journal)
    }

    private func shell(_ arguments: [String], outputLimitBytes: Int = 4096) async throws -> String {
        let result = try await executor.run(
            AndroidCommand(executable: adbPath, arguments: ["-t", transportID, "shell"] + arguments, outputLimitBytes: outputLimitBytes),
            timeoutNanoseconds: 5_000_000_000
        )
        guard result.termination.succeeded else { throw failure("Android rejected the rotation command.") }
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func failure(_ message: String) -> TrailError {
        TrailError(code: .hostTransportUnavailable, message: message, retryable: true)
    }
}
