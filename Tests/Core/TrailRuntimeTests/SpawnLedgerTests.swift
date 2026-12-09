import Foundation
import Testing
@testable import TrailRuntime

@Suite("Spawn ledger")
struct SpawnLedgerTests {
    @Test(
        "A signature keeps the work and drops what differs per call",
        arguments: [
            (
                "/Users/me/Library/Android/sdk/platform-tools/adb",
                ["-s", "emulator-5554", "shell", "dumpsys", "fingerprint"],
                "adb", "shell dumpsys fingerprint"
            ),
            (
                "adb",
                ["-s", "emulator-5556", "shell", "dumpsys activity activities; ps -A"],
                "adb", "shell dumpsys activity activities"
            ),
            (
                "xcrun",
                ["simctl", "spawn", "8F2A7C1E-1B2C-4D3E-9F10-AABBCCDDEEFF", "launchctl", "list"],
                "xcrun", "simctl spawn launchctl list"
            ),
            (
                "xcrun",
                ["simctl", "list", "devices", "--json"],
                "xcrun", "simctl list devices"
            ),
            (
                "adb",
                ["-s", "emulator-5554", "emu", "avd", "name"],
                "adb", "emu avd name"
            ),
            (
                "adb",
                ["-s", "emulator-5554", "shell", "cat", "/proc/1234/stat"],
                "adb", "shell cat"
            ),
            (
                "adb",
                ["-s", "emulator-5554", "forward", "tcp:0", "localabstract:trail"],
                "adb", "forward"
            ),
            ("/usr/bin/pkill", ["-KILL", "-f", "/tmp/workspace"], "pkill", ""),
            (
                "adb",
                ["-s", "emulator-5554", "shell", "input", "text", "hunter2"],
                "adb", "shell input text"
            ),
            (
                "adb",
                ["shell", "settings put secure some_key some_value"],
                "adb", "shell settings put"
            ),
        ] as [(String, [String], String, String)]
    )
    func signature(
        executable: String,
        arguments: [String],
        expectedExecutable: String,
        expectedSubcommand: String
    ) {
        let signature = SpawnSignature.make(executable: executable, arguments: arguments)
        #expect(signature.executable == expectedExecutable)
        #expect(signature.subcommand == expectedSubcommand)
    }

    @Test("Two devices running the same command share one row")
    func sameCommandOnTwoDevicesIsOneRow() {
        let ledger = SpawnLedger(isEnabled: true)
        for serial in ["emulator-5554", "emulator-5556"] {
            ledger.record(
                executable: "adb",
                arguments: ["-s", serial, "shell", "getprop", "sys.boot_completed"],
                durationNanoseconds: 20_000_000,
                outcome: .finished
            )
        }
        let entries = ledger.snapshot()
        #expect(entries.count == 1)
        #expect(entries.first?.count == 2)
        #expect(entries.first?.totalNanoseconds == 40_000_000)
        #expect(entries.first?.meanNanoseconds == 20_000_000)
    }

    @Test("A disabled ledger records nothing and still runs the work")
    func disabledLedgerRecordsNothing() async throws {
        let ledger = SpawnLedger(isEnabled: false)
        let value = try await ledger.measure(executable: "adb", arguments: ["devices"]) { 7 }
        ledger.recordStart(executable: "adb", arguments: ["logcat"])
        #expect(value == 7)
        #expect(ledger.snapshot().isEmpty)
    }

    @Test("A spawn that throws is counted as a failure and the error still reaches the caller")
    func failedSpawnIsCounted() async {
        struct Refused: Error {}
        let ledger = SpawnLedger(isEnabled: true)
        await #expect(throws: Refused.self) {
            try await ledger.measure(executable: "adb", arguments: ["devices"]) {
                throw Refused()
            }
        }
        let entry = ledger.snapshot().first
        #expect(entry?.count == 1)
        #expect(entry?.failures == 1)
    }

    @Test("A long-running process is counted and never timed")
    func longRunningSpawnHasNoDuration() {
        let ledger = SpawnLedger(isEnabled: true)
        ledger.recordStart(executable: "adb", arguments: ["-s", "emulator-5554", "logcat", "-v", "threadtime"])
        let entry = ledger.snapshot().first
        #expect(entry?.signature.subcommand == "logcat")
        #expect(entry?.count == 1)
        #expect(entry?.longRunning == 1)
        #expect(entry?.totalNanoseconds == 0)
        #expect(entry?.meanNanoseconds == nil)
    }

    @Test("Draining closes the window, busiest signature first")
    func drainResetsAndSorts() {
        let ledger = SpawnLedger(isEnabled: true)
        ledger.record(executable: "xcrun", arguments: ["simctl", "list"], durationNanoseconds: 1, outcome: .finished)
        for _ in 0..<3 {
            ledger.record(executable: "adb", arguments: ["devices"], durationNanoseconds: 5, outcome: .finished)
        }
        let window = ledger.drain()
        #expect(window.map(\.signature.executable) == ["adb", "xcrun"])
        #expect(window.first?.maximumNanoseconds == 5)
        #expect(ledger.drain().isEmpty)
    }

    @Test("Each window is one JSON line appended to the file")
    func reporterAppendsOneLinePerWindow() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-spawn-ledger-\(UUID().uuidString)")
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                Issue.record("Temporary directory not removed: \(error)")
            }
        }
        let ledger = SpawnLedger(isEnabled: true)
        let reporter = SpawnLedgerReporter(ledger: ledger, directory: directory, windowSeconds: 60)

        ledger.record(executable: "adb", arguments: ["devices"], durationNanoseconds: 9, outcome: .finished)
        reporter.flush(now: Date(timeIntervalSince1970: 1_800_000_000))
        reporter.flush(now: Date(timeIntervalSince1970: 1_800_000_060))

        let file = directory.appendingPathComponent(SpawnLedgerReporter.fileName)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let first = try decoder.decode(SpawnLedgerWindow.self, from: Data(lines[0].utf8))
        let second = try decoder.decode(SpawnLedgerWindow.self, from: Data(lines[1].utf8))
        #expect(first.totalSpawns == 1)
        #expect(first.entries.first?.signature == SpawnSignature(executable: "adb", subcommand: "devices"))
        // A quiet minute is a result too: the empty window is written.
        #expect(second.totalSpawns == 0)
        #expect(second.entries.isEmpty)
    }
}
