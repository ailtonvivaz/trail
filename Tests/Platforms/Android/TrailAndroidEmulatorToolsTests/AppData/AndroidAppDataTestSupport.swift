import Foundation
import SQLite3
import TrailAndroidShared
@testable import TrailAndroidToolsShared

actor AndroidAppDataTextExecutorStub: AndroidCommandExecuting {
    typealias Handler = @Sendable (AndroidCommand) throws -> AndroidCommandResult

    private let handler: Handler
    private var commands: [AndroidCommand] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        commands.append(command)
        return try handler(command)
    }

    func recordedCommands() -> [AndroidCommand] { commands }
}

actor AndroidAppDataProviderExecutorStub: AndroidCommandExecuting {
    private let serial: String
    private let avdName: String
    private let discoveryOutput: String
    private var bootIdentities: [String]
    private var commands: [AndroidCommand] = []

    init(
        serial: String = "emulator-5554",
        avdName: String = "Pixel_9_API_36",
        bootIdentities: [String],
        discoveryOutput: String = "prefs.xml\n===TRAIL===\n===TRAIL===\n",
    ) {
        self.serial = serial
        self.avdName = avdName
        self.bootIdentities = bootIdentities
        self.discoveryOutput = discoveryOutput
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        commands.append(command)
        let arguments = command.arguments
        if arguments == ["devices", "-l"] {
            return successfulAndroidCommand(
                "List of devices attached\n\(serial)\tdevice product:sdk model:Android_SDK transport_id:1\n",
            )
        }
        if arguments == ["-s", serial, "emu", "avd", "name"] {
            return successfulAndroidCommand("\(avdName)\nOK\n")
        }
        if arguments == ["-s", serial, "shell", "getprop", "sys.boot_completed"] {
            return successfulAndroidCommand("1\n")
        }
        if arguments == [
            "-s", serial, "shell", "cat", "/proc/sys/kernel/random/boot_id",
        ] {
            let bootIdentity: String = if bootIdentities.count > 1 {
                bootIdentities.removeFirst()
            } else {
                bootIdentities.first ?? ""
            }
            return successfulAndroidCommand("\(bootIdentity)\n")
        }
        if arguments.last?.contains("trail_list shared_prefs") == true {
            return successfulAndroidCommand(discoveryOutput)
        }
        if arguments.last?.contains("trail-app-data-list' 'shared_prefs'") == true {
            return successfulAndroidCommand()
        }
        throw AndroidAppDataTestError.sqlite("unexpected provider command: \(arguments)")
    }
}

actor AndroidAppDataBinaryExecutorStub: AndroidAppDataBinaryExecuting {
    private let files: [String: [Data]]
    private var positions: [String: Int] = [:]
    private var arguments: [[String]] = []

    init(files: [String: Data] = [:]) {
        self.files = files.mapValues { [$0] }
    }

    init(sequences: [String: [Data]]) {
        files = sequences
    }

    func run(
        executable _: String,
        arguments: [String],
        standardOutputLimitBytes: Int,
        standardErrorLimitBytes _: Int,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidAppDataBinaryResult {
        self.arguments.append(arguments)
        guard arguments.count == 4,
              Array(arguments.prefix(3)) == ["-s", "emulator-5554", "exec-out"],
              let remoteCommand = arguments.last,
              let fixture = files.first(where: { element in
                  remoteCommand.hasSuffix(" \(AndroidAppDataShell.quote(element.key))")
              }),
              !fixture.value.isEmpty
        else {
            return AndroidAppDataBinaryResult(
                termination: .exited(1),
                standardOutput: Data(),
                standardError: Data("missing fixture".utf8),
                standardOutputTruncated: false,
                standardErrorTruncated: false,
            )
        }
        let position = positions[fixture.key, default: 0]
        positions[fixture.key] = position + 1
        let data = fixture.value[min(position, fixture.value.count - 1)]
        let truncated = data.count > standardOutputLimitBytes
        return AndroidAppDataBinaryResult(
            termination: .exited(0),
            standardOutput: Data(data.prefix(standardOutputLimitBytes)),
            standardError: Data(),
            standardOutputTruncated: truncated,
            standardErrorTruncated: false,
        )
    }

    func recordedArguments() -> [[String]] { arguments }
}

struct AndroidAppDataFailingBinaryExecutorStub: AndroidAppDataBinaryExecuting {
    let error: AndroidScreenshotCommandExecutionError

    func run(
        executable _: String,
        arguments _: [String],
        standardOutputLimitBytes _: Int,
        standardErrorLimitBytes _: Int,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidAppDataBinaryResult {
        throw error
    }
}

func makeAndroidAppDataClient(
    textExecutor: any AndroidCommandExecuting,
    binaryExecutor: any AndroidAppDataBinaryExecuting,
    bootIdentity: String = "11111111-2222-3333-4444-555555555555",
) -> AndroidAppDataCommandClient {
    AndroidAppDataCommandClient(
        adbPath: "/fixture/adb",
        serial: "emulator-5554",
        expectedBootIdentity: bootIdentity,
        commandExecutor: textExecutor,
        binaryExecutor: binaryExecutor,
        timeoutNanoseconds: 1_000_000_000,
    )
}

func successfulAndroidCommand(_ output: String = "") -> AndroidCommandResult {
    AndroidCommandResult(
        termination: .exited(0),
        standardOutput: output,
        standardError: "",
    )
}

func makeAppDataTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "trail-android-app-data-tests-\(UUID().uuidString)",
        isDirectory: true,
    )
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

func createSQLiteFixture(
    at url: URL,
    statements: [String],
    journalModeWAL: Bool = false,
) throws -> OpaquePointer {
    var database: OpaquePointer?
    guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
        throw AndroidAppDataTestError.sqlite("open")
    }
    do {
        if journalModeWAL {
            try executeSQLite(database, "PRAGMA journal_mode=WAL;")
            try executeSQLite(database, "PRAGMA wal_autocheckpoint=0;")
        }
        for statement in statements {
            try executeSQLite(database, statement)
        }
        return database
    } catch {
        sqlite3_close(database)
        throw error
    }
}

func executeSQLite(_ database: OpaquePointer, _ sql: String) throws {
    var errorMessage: UnsafeMutablePointer<CChar>?
    let status = sqlite3_exec(database, sql, nil, nil, &errorMessage)
    guard status == SQLITE_OK else {
        let message = errorMessage.map { String(cString: $0) } ?? "unknown"
        if let errorMessage { sqlite3_free(errorMessage) }
        throw AndroidAppDataTestError.sqlite(message)
    }
}

enum AndroidAppDataTestError: Error {
    case sqlite(String)
}
