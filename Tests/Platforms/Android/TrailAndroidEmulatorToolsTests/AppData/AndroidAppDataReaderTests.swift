// Reads SQLite fixtures: Apple's SQLite3 module, or the system library through CTrailSQLite off Apple.
#if canImport(SQLite3) || canImport(CTrailSQLite)
#if canImport(SQLite3)
import SQLite3
#else
import CTrailSQLite
#endif
import Foundation
import Testing
import TrailAndroidEmulator
import TrailAndroidShared
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

@Suite("Android App Data reader")
struct AndroidAppDataReaderTests {
    private let applicationID = "com.trail.fixture"
    private let bootIdentity = "11111111-2222-3333-4444-555555555555"

    @Test("Discovery uses one run-as round-trip and classifies known Android sources")
    func discoversSources() async throws {
        let expectedBoot = bootIdentity
        let text = AndroidAppDataTextExecutorStub { command in
            if command.arguments.last == "/proc/sys/kernel/random/boot_id" {
                return successfulAndroidCommand(expectedBoot + "\n")
            }
            guard command.arguments.count == 4,
                  Array(command.arguments.prefix(3)) == ["-s", "emulator-5554", "shell"],
                  command.arguments.last?.hasPrefix(
                      "run-as 'com.trail.fixture' sh -c 'trail_root=$(pwd -P); ",
                  ) == true,
                  command.arguments.last?.hasSuffix("; true'") == true,
                  command.arguments.last?.contains("trail_list shared_prefs") == true,
                  command.arguments.last?.contains("trail_list databases") == true,
                  command.arguments.last?.contains("trail_list files/mmkv") == true
            else { throw AndroidAppDataTestError.sqlite("unexpected command") }
            return successfulAndroidCommand([
                "prefs.xml",
                "===TRAIL===",
                "RKStorage",
                "app.db-wal",
                "app.db-shm",
                "===TRAIL===",
                "mmkv.default",
                "mmkv.default.crc",
            ].joined(separator: "\n"))
        }
        let binary = AndroidAppDataBinaryExecutorStub()
        let reader = AndroidAppDataReader(
            client: makeAndroidAppDataClient(
                textExecutor: text,
                binaryExecutor: binary,
                bootIdentity: bootIdentity,
            ),
            applicationID: applicationID,
        )

        let payload = try await reader.listSources()

        #expect(payload.sources.map { "\($0.kind.rawValue):\($0.sourceID)" } == [
            "asyncStorage:databases/RKStorage",
            "mmkv:files/mmkv/mmkv.default",
            "userDefaults:shared_prefs",
        ])
        let commands = await text.recordedCommands()
        #expect(commands.count(where: { $0.arguments.last?.contains("===TRAIL===") == true }) == 1)
        #expect(commands.count == 2)
    }

    @Test("Provider accepts only opaque source IDs issued by listSources")
    func enforcesProviderIssuedSourceIDs() async throws {
        let sessionBootIdentity = "123e4567-e89b-42d3-a456-426614174000"
        let executor = AndroidAppDataProviderExecutorStub(
            bootIdentities: [sessionBootIdentity],
        )
        let provider = AndroidEmulatorToolsProvider(
            tools: providerHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in
            let request = try AppDataListSourcesRequest(applicationID: applicationID)
            let first = try await provider.listAppDataSources(request, for: fixture.context)
            let second = try await provider.listAppDataSources(request, for: fixture.context)
            let listed = try #require(first.sources.first)

            #expect(listed.sourceID.hasPrefix("android-app-data-"))
            #expect(listed.sourceID != "shared_prefs")
            #expect(second.sources.first?.sourceID == listed.sourceID)

            let content = try await provider.readAppDataContent(
                AppDataReadContentRequest(
                    applicationID: applicationID,
                    sourceID: listed.sourceID,
                ),
                for: fixture.context,
            )
            guard case let .keyValue(groups, _, _) = content else {
                Issue.record("The listed SharedPreferences token must resolve to key-value content")
                return
            }
            #expect(groups.isEmpty)

            do {
                _ = try await provider.readAppDataContent(
                    AppDataReadContentRequest(
                        applicationID: applicationID,
                        sourceID: "shared_prefs",
                    ),
                    for: fixture.context,
                )
                Issue.record("A syntactically valid path that was not issued must be rejected")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
                #expect(error.details.contains {
                    $0.key == "reason" && $0.value == "provider_token"
                })
            }
        }
    }

    @Test("Provider confirms the Session boot fence before publishing a source list")
    func confirmsSessionBeforePublishing() async throws {
        let expectedBootIdentity = "123e4567-e89b-42d3-a456-426614174000"
        let changedBootIdentity = "223e4567-e89b-42d3-a456-426614174000"
        let executor = AndroidAppDataProviderExecutorStub(
            bootIdentities: [expectedBootIdentity, changedBootIdentity],
        )
        let provider = AndroidEmulatorToolsProvider(
            tools: providerHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            do {
                _ = try await provider.listAppDataSources(
                    AppDataListSourcesRequest(applicationID: applicationID),
                    for: fixture.context,
                )
                Issue.record("A source list crossing an Emulator reboot must not be published")
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged)
                #expect(error.retryable)
                #expect(error.details.contains {
                    $0.key == "actualBootIdentity" && $0.value == changedBootIdentity
                })
            }
        }
    }

    @Test("Denied run-as is a truthful empty result instead of a transport crash")
    func reportsNonDebuggableApplication() async throws {
        let expectedBoot = bootIdentity
        let text = AndroidAppDataTextExecutorStub { command in
            if command.arguments.last == "/proc/sys/kernel/random/boot_id" {
                return successfulAndroidCommand(expectedBoot)
            }
            return AndroidCommandResult(
                termination: .exited(1),
                standardOutput: "",
                standardError: "run-as: package not debuggable",
            )
        }
        let reader = AndroidAppDataReader(
            client: makeAndroidAppDataClient(
                textExecutor: text,
                binaryExecutor: AndroidAppDataBinaryExecutorStub(),
                bootIdentity: bootIdentity,
            ),
            applicationID: applicationID,
        )

        let payload = try await reader.listSources()

        #expect(payload.sources.isEmpty)
        #expect(payload.note?.contains("not debuggable") == true)
    }

    @Test("SharedPreferences files are read with binary-safe exec-out and grouped by file")
    func readsSharedPreferences() async throws {
        let expectedBoot = bootIdentity
        let text = AndroidAppDataTextExecutorStub { command in
            if command.arguments.last == "/proc/sys/kernel/random/boot_id" {
                return successfulAndroidCommand(expectedBoot)
            }
            if command.arguments.last?.contains("trail-app-data-list' 'shared_prefs'") == true {
                return successfulAndroidCommand("a.xml\nb.xml\n")
            }
            throw AndroidAppDataTestError.sqlite("unexpected command")
        }
        let binary = AndroidAppDataBinaryExecutorStub(files: [
            "shared_prefs/a.xml": Data("<map><int name=\"x\" value=\"1\" /></map>".utf8),
            "shared_prefs/b.xml": Data("<map><string name=\"y\">two</string></map>".utf8),
        ])
        let reader = AndroidAppDataReader(
            client: makeAndroidAppDataClient(
                textExecutor: text,
                binaryExecutor: binary,
                bootIdentity: bootIdentity,
            ),
            applicationID: applicationID,
        )

        let content = try await reader.readContent(sourceID: "shared_prefs")
        guard case let .keyValue(groups, _, truncated) = content else {
            Issue.record("Expected key-value App Data")
            return
        }

        #expect(!truncated)
        #expect(groups.map(\.name) == ["a.xml", "b.xml"])
        #expect(groups[0].entries.first?.value == "1")
        #expect(groups[1].entries.first?.value == "two")
        let binaryArguments = await binary.recordedArguments()
        #expect(binaryArguments.allSatisfy {
            $0.count == 4
                && $0[2] == "exec-out"
                && $0[3].hasPrefix("run-as 'com.trail.fixture' sh -c '")
                && $0[3].contains("exec 3<")
                && $0[3].contains("realpath --")
                && $0[3].contains("exec cat <&3")
        })
    }

    @Test("SharedPreferences preserves operational timeout and output-bound errors")
    func preservesSharedPreferencesOperationalErrors() async throws {
        let expectedBoot = bootIdentity
        let text = AndroidAppDataTextExecutorStub { command in
            if command.arguments.last?.contains("trail-app-data-list' 'shared_prefs'") == true {
                return successfulAndroidCommand("a.xml\n")
            }
            return successfulAndroidCommand(expectedBoot)
        }
        let timeoutReader = AndroidAppDataReader(
            client: makeAndroidAppDataClient(
                textExecutor: text,
                binaryExecutor: AndroidAppDataFailingBinaryExecutorStub(error: .timedOut),
                bootIdentity: bootIdentity,
            ),
            applicationID: applicationID,
        )

        do {
            _ = try await timeoutReader.readContent(sourceID: "shared_prefs")
            Issue.record("An ADB timeout must not be reported as an empty preferences group")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
        }

        let boundedBinary = AndroidAppDataBinaryExecutorStub(files: [
            "shared_prefs/a.xml": Data(repeating: 0x61, count: 32),
        ])
        let client = makeAndroidAppDataClient(
            textExecutor: text,
            binaryExecutor: boundedBinary,
            bootIdentity: bootIdentity,
        )
        do {
            _ = try await client.readBinary(
                relativePath: "shared_prefs/a.xml",
                applicationID: applicationID,
                maximumBytes: 8,
            )
            Issue.record("A bounded binary read must never return a partial payload")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.details.contains {
                $0.key == "reason" && $0.value == "output_bound"
            })
        }
    }

    @Test("Canonical container fence rejects a symlink escaping an App Data root")
    func rejectsSymlinkEscape() throws {
        let fixtureDirectory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let container = fixtureDirectory.appendingPathComponent("container", isDirectory: true)
        let databases = container.appendingPathComponent("databases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: databases,
            withIntermediateDirectories: true,
        )
        let outside = fixtureDirectory.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: databases.appendingPathComponent("escape.db"),
            withDestinationURL: outside,
        )

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            AndroidAppDataShell.canonicalFileScript(
                finalCommand: "exec cat <&3",
            ),
            "trail-app-data-test",
            "databases/escape.db",
        ]
        process.currentDirectoryURL = container
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()

        #expect(process.terminationStatus == 73)
        #expect(output.fileHandleForReading.readDataToEndOfFile().isEmpty)
    }

    @Test("Descriptor fences resolve the FD owned by the run-as shell")
    func anchorsDescriptorFenceToOwningShell() {
        let commands = [
            AndroidAppDataShell.readFileCommand(
                applicationID: applicationID,
                relativePath: "shared_prefs/trail-native-sample.xml",
            ),
            AndroidAppDataShell.fileExistsCommand(
                applicationID: applicationID,
                relativePath: "databases/sample.db-wal",
            ),
            AndroidAppDataShell.listDirectoryCommand(
                applicationID: applicationID,
                relativeDirectory: "shared_prefs",
            ),
            AndroidAppDataShell.discoveryCommand(
                applicationID: applicationID,
                separator: "===TRAIL===",
            ),
        ]

        for command in commands {
            #expect(command.contains("trail_shell_pid=$$"))
            #expect(command.contains("/proc/$trail_shell_pid/fd/3"))
            #expect(!command.contains("/proc/self/fd/3"))
        }
    }

    @Test("A missing optional SQLite sidecar is a successful negative existence probe")
    func probesMissingSQLiteSidecarWithoutTransportFailure() throws {
        let fixtureDirectory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let container = fixtureDirectory.appendingPathComponent("container", isDirectory: true)
        let databases = container.appendingPathComponent("databases", isDirectory: true)
        try FileManager.default.createDirectory(
            at: databases,
            withIntermediateDirectories: true,
        )

        func probe(_ relativePath: String) throws -> (
            status: Int32,
            standardOutput: String,
            standardError: String
        ) {
            let process = Process()
            let standardOutput = Pipe()
            let standardError = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                "-c",
                AndroidAppDataShell.fileExistsScript(),
                "trail-app-data-exists",
                relativePath,
            ]
            process.currentDirectoryURL = container
            process.standardOutput = standardOutput
            process.standardError = standardError
            try process.run()
            process.waitUntilExit()
            return (
                process.terminationStatus,
                String(
                    decoding: standardOutput.fileHandleForReading.readDataToEndOfFile(),
                    as: UTF8.self,
                ),
                String(
                    decoding: standardError.fileHandleForReading.readDataToEndOfFile(),
                    as: UTF8.self,
                ),
            )
        }

        let missing = try probe("databases/events-wal")
        #expect(missing.status == 0)
        #expect(missing.standardOutput == "missing\n")
        #expect(missing.standardError.isEmpty)
    }

    @Test("SQLite captures a stable db-wal snapshot and removes every host temporary copy")
    func readsWALSnapshotAndCleansTemporaryFiles() async throws {
        let fixtureDirectory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let databaseURL = fixtureDirectory.appendingPathComponent("remote.db")
        let database = try createSQLiteFixture(
            at: databaseURL,
            statements: [
                "CREATE TABLE items(id INTEGER, value TEXT);",
                "INSERT INTO items VALUES(1, 'from-wal');",
            ],
            journalModeWAL: true,
        )
        defer { sqlite3_close(database) }
        let walURL = URL(fileURLWithPath: databaseURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: databaseURL.path + "-shm")
        let files = try [
            "databases/items with space.db": Data(contentsOf: databaseURL),
            "databases/items with space.db-wal": Data(contentsOf: walURL),
            "databases/items with space.db-shm": Data(contentsOf: shmURL),
        ]
        let expectedBoot = bootIdentity
        let text = AndroidAppDataTextExecutorStub { command in
            if command.arguments.last == "/proc/sys/kernel/random/boot_id" {
                return successfulAndroidCommand(expectedBoot)
            }
            if let remoteCommand = command.arguments.last,
               let path = files.keys.first(where: {
                   remoteCommand.hasSuffix(" \(AndroidAppDataShell.quote($0))")
               })
            {
                _ = path
                return successfulAndroidCommand("present\n")
            }
            return successfulAndroidCommand("missing\n")
        }
        let binary = AndroidAppDataBinaryExecutorStub(files: files)
        let reader = AndroidAppDataReader(
            client: makeAndroidAppDataClient(
                textExecutor: text,
                binaryExecutor: binary,
                bootIdentity: bootIdentity,
            ),
            applicationID: applicationID,
            temporaryDirectory: fixtureDirectory,
        )

        let page = try await reader.readTable(
            sourceID: "databases/items with space.db",
            table: "items",
            offset: 0,
            limit: 100,
            includeInternal: false,
        )

        #expect(page.columns == ["id", "value"])
        #expect(page.rows == [["1", "from-wal"]])
        let retained = try FileManager.default.contentsOfDirectory(
            at: fixtureDirectory,
            includingPropertiesForKeys: nil,
        )
        #expect(retained.allSatisfy { !$0.lastPathComponent.hasPrefix("trail-android-app-data-") })
        let binaryArguments = await binary.recordedArguments()
        #expect(binaryArguments.compactMap(\.last).contains {
            $0.hasSuffix(" 'databases/items with space.db-wal'")
        })
        #expect(!binaryArguments.compactMap(\.last).contains {
            $0.hasSuffix(" 'databases/items with space.db-shm'")
        })
        let commands = await text.recordedCommands()
        #expect(commands.count(where: {
            $0.arguments.last == "/proc/sys/kernel/random/boot_id"
        }) == 3)
    }

    @Test("Changing SQLite generations fail retryably and clean every partial snapshot")
    func rejectsUnstableSQLiteSnapshotAndCleans() async throws {
        let fixtureDirectory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let first = Data("SQLite format 3\0generation-a".utf8)
        let second = Data("SQLite format 3\0generation-b".utf8)
        let sourceID = "databases/racing.db"
        let binary = AndroidAppDataBinaryExecutorStub(sequences: [
            sourceID: [first, second, first, second],
        ])
        let expectedBoot = bootIdentity
        let text = AndroidAppDataTextExecutorStub { command in
            if command.arguments.last == "/proc/sys/kernel/random/boot_id" {
                return successfulAndroidCommand(expectedBoot)
            }
            return successfulAndroidCommand("missing\n")
        }
        let reader = AndroidAppDataReader(
            client: makeAndroidAppDataClient(
                textExecutor: text,
                binaryExecutor: binary,
                bootIdentity: bootIdentity,
            ),
            applicationID: applicationID,
            temporaryDirectory: fixtureDirectory,
        )

        do {
            _ = try await reader.readContent(sourceID: sourceID)
            Issue.record("An unstable SQLite snapshot must not be exposed")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.retryable)
            #expect(error.details.contains {
                $0.key == "reason" && $0.value == "unstable_snapshot"
            })
        }
        let retained = try FileManager.default.contentsOfDirectory(
            at: fixtureDirectory,
            includingPropertiesForKeys: nil,
        )
        #expect(retained.allSatisfy {
            !$0.lastPathComponent.hasPrefix("trail-android-app-data-")
        })
    }

    @Test("Cancellation interrupts SQLite work and removes the local snapshot")
    func cancelsSQLiteSnapshotAndCleans() async throws {
        let fixtureDirectory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let databaseURL = fixtureDirectory.appendingPathComponent("remote-cancel.db")
        let writable = try createSQLiteFixture(
            at: databaseURL,
            statements: ["CREATE TABLE values_table(value INTEGER);"],
        )
        sqlite3_close(writable)
        let sourceID = "databases/cancel.db"
        let binary = try AndroidAppDataBinaryExecutorStub(files: [
            sourceID: Data(contentsOf: databaseURL),
        ])
        let expectedBoot = bootIdentity
        let text = AndroidAppDataTextExecutorStub { command in
            if command.arguments.last == "/proc/sys/kernel/random/boot_id" {
                return successfulAndroidCommand(expectedBoot)
            }
            return successfulAndroidCommand("missing\n")
        }
        let reader = AndroidAppDataReader(
            client: makeAndroidAppDataClient(
                textExecutor: text,
                binaryExecutor: binary,
                bootIdentity: bootIdentity,
            ),
            applicationID: applicationID,
            temporaryDirectory: fixtureDirectory,
        )

        // The snapshot is open and the query about to run: the signal that cancelling now interrupts SQLite.
        let (queryStarted, startedSignal) = AsyncStream<Void>.makeStream()
        let read = Task {
            try await reader.withSQLiteSnapshot(relativeDatabasePath: sourceID) { database in
                startedSignal.yield()
                return try database.scalarInt64(
                    "WITH RECURSIVE counter(value) AS ("
                        + "SELECT 1 UNION ALL SELECT value + 1 FROM counter "
                        + "WHERE value < 1000000000) SELECT sum(value) FROM counter",
                )
            }
        }
        var startedIterator = queryStarted.makeAsyncIterator()
        _ = await startedIterator.next()
        read.cancel()
        do {
            _ = try await read.value
            Issue.record("Cancelling a snapshot query must stop the SQLite work")
        } catch is CancellationError {
            // Expected.
        }

        let retained = try FileManager.default.contentsOfDirectory(
            at: fixtureDirectory,
            includingPropertiesForKeys: nil,
        )
        #expect(retained.allSatisfy {
            !$0.lastPathComponent.hasPrefix("trail-android-app-data-")
        })
    }

    @Test("A reboot during a read invalidates the captured App Data")
    func rejectsChangedBootIdentity() async throws {
        let text = AndroidAppDataTextExecutorStub { command in
            if command.arguments.last == "/proc/sys/kernel/random/boot_id" {
                return successfulAndroidCommand("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
            }
            if command.arguments.last?.contains("trail-app-data-list' 'shared_prefs'") == true {
                return successfulAndroidCommand("")
            }
            throw AndroidAppDataTestError.sqlite("unexpected command")
        }
        let reader = AndroidAppDataReader(
            client: makeAndroidAppDataClient(
                textExecutor: text,
                binaryExecutor: AndroidAppDataBinaryExecutorStub(),
                bootIdentity: bootIdentity,
            ),
            applicationID: applicationID,
        )

        do {
            _ = try await reader.readContent(sourceID: "shared_prefs")
            Issue.record("A read crossing an emulator reboot must fail")
        } catch let error as TrailError {
            #expect(error.code == .deviceChanged)
        }
    }

    @Test("Capability discovery advertises the three implemented App Data operations")
    func advertisesCapabilities() {
        let adb = AndroidResolvedHostTool(
            tool: .adb,
            executablePath: "/fixture/adb",
            source: .explicitOverride,
            searchAttempts: [],
        )
        let emulator = AndroidResolvedHostTool(
            tool: .emulator,
            executablePath: "/fixture/emulator",
            source: .explicitOverride,
            searchAttempts: [],
        )
        let provider = AndroidEmulatorToolsProvider(
            tools: AndroidHostToolResolution(adb: adb, emulator: emulator),
            commandExecutor: AndroidAppDataTextExecutorStub { _ in successfulAndroidCommand() },
        )

        let capability = provider.appDataCapabilities.first

        #expect(capability?.id == .appData)
        #expect(capability?.status == .degraded)
        #expect(capability?.operations.map(\.id) == ["listSources", "readContent", "readTable"])
        #expect(capability?.operations.allSatisfy { $0.status == .degraded } == true)
        #expect(capability?.diagnostic?.code == "android_app_data_run_as_conditional")
    }

    private func providerHostTools() -> AndroidHostToolResolution {
        let adb = AndroidResolvedHostTool(
            tool: .adb,
            executablePath: "/fixture/adb",
            source: .explicitOverride,
            searchAttempts: [],
        )
        let emulator = AndroidResolvedHostTool(
            tool: .emulator,
            executablePath: "/fixture/emulator",
            source: .explicitOverride,
            searchAttempts: [],
        )
        return AndroidHostToolResolution(adb: adb, emulator: emulator)
    }
}
#endif
