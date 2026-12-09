import Foundation
import Testing

@testable import TrailAndroidShared

@Suite("Android host tool resolution")
struct AndroidHostToolResolverTests {
    @Test("Explicit tool paths take precedence over SDK and PATH candidates")
    func explicitOverridesTakePrecedence() throws {
        let resolver = AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: ["/configured/adb", "/configured/emulator"]
            )
        )

        let resolution = try resolver.resolve(
            overrides: AndroidHostToolOverrides(
                adbPath: "/configured/adb",
                emulatorPath: "/configured/emulator"
            ),
            environment: AndroidHostEnvironment(
                variables: [
                    "ANDROID_HOME": "/sdk",
                    "PATH": "/usr/bin:/bin",
                ],
                platform: .posix
            )
        )

        #expect(resolution.adb.executablePath == "/configured/adb")
        #expect(resolution.adb.source == .explicitOverride)
        #expect(resolution.adb.searchAttempts.map(\.path) == ["/configured/adb"])
        #expect(resolution.emulator.executablePath == "/configured/emulator")
        #expect(resolution.emulator.source == .explicitOverride)
    }

    @Test("An unavailable explicit override fails without silently falling back")
    func unavailableExplicitOverrideFails() {
        let resolver = AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: ["/sdk/platform-tools/adb"]
            )
        )

        #expect(throws: AndroidHostToolResolutionError.self) {
            _ = try resolver.resolve(
                .adb,
                explicitOverride: "/configured/missing-adb",
                environment: AndroidHostEnvironment(
                    variables: ["ANDROID_HOME": "/sdk"],
                    platform: .posix
                )
            )
        }

        do {
            _ = try resolver.resolve(
                .adb,
                explicitOverride: "/configured/missing-adb",
                environment: AndroidHostEnvironment(
                    variables: ["ANDROID_HOME": "/sdk"],
                    platform: .posix
                )
            )
            Issue.record("Expected the invalid override to fail")
        } catch let error as AndroidHostToolResolutionError {
            #expect(error.diagnostic.code == "android_host_tool_override_unavailable")
            #expect(error.diagnostic.searchAttempts.map(\.path) == ["/configured/missing-adb"])
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("ANDROID_HOME canonical layout precedes ANDROID_SDK_ROOT and PATH")
    func androidHomePrecedesOtherSources() throws {
        let resolver = AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: [
                    "/home-sdk/platform-tools/adb",
                    "/home-sdk/emulator/emulator",
                    "/root-sdk/platform-tools/adb",
                    "/tools/adb",
                ]
            )
        )

        let resolution = try resolver.resolve(
            environment: AndroidHostEnvironment(
                variables: [
                    "ANDROID_HOME": "/home-sdk/",
                    "ANDROID_SDK_ROOT": "/root-sdk",
                    "PATH": "/tools:/usr/bin",
                ],
                platform: .posix
            )
        )

        #expect(resolution.adb.executablePath == "/home-sdk/platform-tools/adb")
        #expect(resolution.adb.source == .androidHome)
        #expect(resolution.emulator.executablePath == "/home-sdk/emulator/emulator")
        #expect(resolution.emulator.source == .androidHome)
    }

    @Test("ANDROID_SDK_ROOT is used when ANDROID_HOME candidates are unavailable")
    func sdkRootFallback() throws {
        let resolver = AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: ["/root-sdk/platform-tools/adb"]
            )
        )

        let resolved = try resolver.resolve(
            .adb,
            environment: AndroidHostEnvironment(
                variables: [
                    "ANDROID_HOME": "/stale-sdk",
                    "ANDROID_SDK_ROOT": "/root-sdk",
                    "PATH": "/tools",
                ],
                platform: .posix
            )
        )

        #expect(resolved.executablePath == "/root-sdk/platform-tools/adb")
        #expect(resolved.source == .androidSDKRoot)
        #expect(
            resolved.searchAttempts.map(\.path) == [
                "/stale-sdk/platform-tools/adb",
                "/root-sdk/platform-tools/adb",
            ]
        )
    }

    @Test("PATH is searched in order after SDK layouts")
    func pathFallback() throws {
        let resolver = AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: ["/second/emulator"]
            )
        )

        let resolved = try resolver.resolve(
            .emulator,
            environment: AndroidHostEnvironment(
                variables: ["PATH": "/first:/second:/third"],
                platform: .posix
            )
        )

        #expect(resolved.executablePath == "/second/emulator")
        #expect(resolved.source == .path(index: 1))
        #expect(resolved.searchAttempts.map(\.path) == ["/first/emulator", "/second/emulator"])
    }

    @Test("The Android Studio default SDK is found when the environment names none")
    func knownLocationWithoutEnvironment() throws {
        // Measured: an app opened from the Dock gets launchd's environment (HOME, a
        // minimal PATH, no ANDROID_HOME) and reported "Android: not configured" with the SDK
        // installed in ~/Library/Android/sdk.
        let resolver = AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: [
                    "/Users/u/Library/Android/sdk/platform-tools/adb",
                    "/Users/u/Library/Android/sdk/emulator/emulator",
                ]
            )
        )

        let resolution = try resolver.resolve(
            environment: AndroidHostEnvironment(
                variables: ["HOME": "/Users/u", "PATH": "/usr/bin:/bin"],
                platform: .posix
            )
        )

        #expect(resolution.adb.executablePath == "/Users/u/Library/Android/sdk/platform-tools/adb")
        #expect(resolution.adb.source == .knownLocation)
        #expect(resolution.emulator.executablePath == "/Users/u/Library/Android/sdk/emulator/emulator")
        #expect(
            resolution.emulator.searchAttempts.map(\.path) == [
                "/usr/bin/emulator",
                "/bin/emulator",
                "/Users/u/Library/Android/sdk/emulator/emulator",
            ]
        )
    }

    @Test("The environment and PATH still precede the known location")
    func environmentPrecedesKnownLocation() throws {
        let resolver = AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: [
                    "/custom-sdk/platform-tools/adb",
                    "/Users/u/Library/Android/sdk/platform-tools/adb",
                    "/tools/emulator",
                    "/Users/u/Library/Android/sdk/emulator/emulator",
                ]
            )
        )

        let resolution = try resolver.resolve(
            environment: AndroidHostEnvironment(
                variables: ["HOME": "/Users/u", "ANDROID_HOME": "/custom-sdk", "PATH": "/tools"],
                platform: .posix
            )
        )

        #expect(resolution.adb.source == .androidHome)
        #expect(resolution.emulator.executablePath == "/tools/emulator")
        #expect(resolution.emulator.source == .path(index: 0))
    }

    @Test("Linux and Windows known locations follow Android Studio's defaults")
    func knownLocationsPerPlatform() throws {
        let linux = try AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: ["/home/u/Android/Sdk/platform-tools/adb"]
            )
        ).resolve(
            .adb,
            environment: AndroidHostEnvironment(variables: ["HOME": "/home/u"], platform: .posix)
        )
        #expect(linux.executablePath == "/home/u/Android/Sdk/platform-tools/adb")
        #expect(linux.source == .knownLocation)

        let windows = try AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: ["C:\\Users\\u\\AppData\\Local\\Android\\Sdk\\platform-tools\\adb.exe"],
                caseInsensitive: true
            )
        ).resolve(
            .adb,
            environment: AndroidHostEnvironment(
                variables: ["LocalAppData": "C:\\Users\\u\\AppData\\Local"],
                platform: .windows
            )
        )
        #expect(windows.executablePath == "C:\\Users\\u\\AppData\\Local\\Android\\Sdk\\platform-tools\\adb.exe")
        #expect(windows.source == .knownLocation)
    }

    @Test("Windows uses case-insensitive environment keys, separators, and exe names")
    func windowsLayout() throws {
        let resolver = AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(
                executablePaths: [
                    "C:\\Android\\Sdk\\platform-tools\\adb.exe",
                    "D:\\Tools\\emulator.exe",
                ],
                caseInsensitive: true
            )
        )

        let resolution = try resolver.resolve(
            environment: AndroidHostEnvironment(
                variables: [
                    "android_home": "C:\\Android\\Sdk\\",
                    "Path": "C:\\Windows\\System32;D:\\Tools",
                ],
                platform: .windows
            )
        )

        #expect(resolution.adb.executablePath == "C:\\Android\\Sdk\\platform-tools\\adb.exe")
        #expect(resolution.adb.source == .androidHome)
        #expect(resolution.emulator.executablePath == "D:\\Tools\\emulator.exe")
        #expect(resolution.emulator.source == .path(index: 1))
    }

    @Test("Not-found errors retain every inspected path for diagnostics")
    func notFoundDiagnostic() {
        let resolver = AndroidHostToolResolver(
            fileSystem: StubAndroidHostToolFileSystem(executablePaths: [])
        )

        do {
            _ = try resolver.resolve(
                .adb,
                environment: AndroidHostEnvironment(
                    variables: [
                        "ANDROID_HOME": "/sdk",
                        "PATH": "/one:/two",
                    ],
                    platform: .posix
                )
            )
            Issue.record("Expected resolution to fail")
        } catch let error as AndroidHostToolResolutionError {
            #expect(error.diagnostic.code == "android_host_tool_not_found")
            #expect(error.diagnostic.tool == .adb)
            #expect(
                error.diagnostic.searchAttempts.map(\.path) == [
                    "/sdk/platform-tools/adb",
                    "/one/adb",
                    "/two/adb",
                    "/opt/homebrew/bin/adb",
                    "/usr/local/bin/adb",
                ]
            )
            #expect(error.description.contains("/sdk/platform-tools/adb"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}

@Suite("Android host command model")
struct AndroidHostCommandTests {
    @Test("Commands preserve executable and argv as separate values")
    func commandKeepsStructuredArguments() {
        let command = AndroidCommand(
            executable: "/sdk/platform-tools/adb",
            arguments: ["-s", "emulator-5554", "shell", "getprop", "sys.boot_completed"],
            environment: ["ADB_TRACE": "transport"]
        )

        #expect(command.executable == "/sdk/platform-tools/adb")
        #expect(
            command.arguments == [
                "-s",
                "emulator-5554",
                "shell",
                "getprop",
                "sys.boot_completed",
            ]
        )
        #expect(command.environment == ["ADB_TRACE": "transport"])
    }

    @Test(
        "Only exit status zero succeeds",
        arguments: [
            (AndroidCommandTermination.exited(0), true),
            (AndroidCommandTermination.exited(1), false),
            (AndroidCommandTermination.signaled(9), false),
        ]
    )
    func terminationSuccess(
        termination: AndroidCommandTermination,
        expected: Bool
    ) {
        #expect(termination.succeeded == expected)
    }

    @Test("The execution protocol is injectable without starting a real process")
    func injectedExecutor() async throws {
        let executor: any AndroidCommandExecuting = StubAndroidCommandExecutor(
            result: AndroidCommandResult(
                termination: .exited(0),
                standardOutput: "Pixel_9_API_36\n",
                standardError: ""
            )
        )

        let result = try await executor.run(
            AndroidCommand(executable: "/sdk/emulator/emulator", arguments: ["-list-avds"]),
            timeoutNanoseconds: 1_000_000
        )

        #expect(result.termination.succeeded)
        #expect(result.standardOutput == "Pixel_9_API_36\n")
    }
}

private struct StubAndroidHostToolFileSystem: AndroidHostToolFileSystem {
    let executablePaths: Set<String>
    let caseInsensitive: Bool

    init(executablePaths: Set<String>, caseInsensitive: Bool = false) {
        self.executablePaths = executablePaths
        self.caseInsensitive = caseInsensitive
    }

    func isExecutableFile(
        atPath path: String,
        platform: AndroidHostPlatform
    ) -> Bool {
        if caseInsensitive || platform == .windows {
            return executablePaths.contains { candidate in
                candidate.caseInsensitiveCompare(path) == .orderedSame
            }
        }
        return executablePaths.contains(path)
    }
}

private struct StubAndroidCommandExecutor: AndroidCommandExecuting {
    let result: AndroidCommandResult

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        result
    }
}

@Suite("Android platform configuration evidence")
struct AndroidPlatformConfigurationEvidenceTests {
    private static func error(
        variables: [String: String],
        executables: Set<String> = [],
        override: String? = nil
    ) -> AndroidHostToolResolutionError? {
        do {
            _ = try AndroidHostToolResolver(
                fileSystem: StubAndroidHostToolFileSystem(executablePaths: executables)
            ).resolve(
                overrides: AndroidHostToolOverrides(adbPath: override),
                environment: AndroidHostEnvironment(variables: variables, platform: .posix)
            )
            return nil
        } catch let error as AndroidHostToolResolutionError {
            return error
        } catch {
            Issue.record("Unexpected error: \(error)")
            return nil
        }
    }

    @Test("No adb anywhere and no SDK root is an absent SDK")
    func absentSDK() throws {
        let environment = AndroidHostEnvironment(variables: ["PATH": "/usr/bin"], platform: .posix)
        let failure = try #require(Self.error(variables: ["PATH": "/usr/bin"]))
        #expect(failure.indicatesAbsentSDK(environment: environment, directoryExists: { _ in false }))
    }

    @Test("An existing SDK root without adb, a bad override or a missing emulator is broken")
    func brokenSDK() throws {
        let rooted = AndroidHostEnvironment(variables: ["ANDROID_HOME": "/sdk"], platform: .posix)
        let missingADB = try #require(Self.error(variables: ["ANDROID_HOME": "/sdk"]))
        #expect(!missingADB.indicatesAbsentSDK(environment: rooted, directoryExists: { $0 == "/sdk" }))

        let plain = AndroidHostEnvironment(variables: [:], platform: .posix)
        let override = try #require(Self.error(variables: [:], override: "/missing/adb"))
        #expect(!override.indicatesAbsentSDK(environment: plain, directoryExists: { _ in false }))

        let partial = try #require(Self.error(
            variables: ["ANDROID_HOME": "/sdk"],
            executables: ["/sdk/platform-tools/adb"]
        ))
        #expect(!partial.indicatesAbsentSDK(environment: rooted, directoryExists: { $0 == "/sdk" }))
    }

    @Test("The known SDK location on disk without the emulator is a partial SDK, not an absent one")
    func knownLocationWithoutEmulator() throws {
        let variables = ["HOME": "/Users/u", "PATH": "/usr/bin"]
        let environment = AndroidHostEnvironment(variables: variables, platform: .posix)
        let failure = try #require(Self.error(
            variables: variables,
            executables: ["/Users/u/Library/Android/sdk/platform-tools/adb"]
        ))
        #expect(!failure.indicatesAbsentSDK(
            environment: environment,
            directoryExists: { $0 == "/Users/u/Library/Android/sdk" }
        ))
        #expect(failure.indicatesAbsentSDK(environment: environment, directoryExists: { _ in false }))
    }

    @Test("adb alone on the PATH, with no SDK root on disk, is no emulator SDK")
    func platformToolsOnly() throws {
        // Measured: Homebrew's android-platform-tools gives adb in /opt/homebrew/bin
        // while ANDROID_HOME still names a removed SDK; that host has no Android emulator.
        let variables = ["ANDROID_HOME": "/gone/sdk", "PATH": "/opt/homebrew/bin"]
        let environment = AndroidHostEnvironment(variables: variables, platform: .posix)
        let failure = try #require(Self.error(
            variables: variables,
            executables: ["/opt/homebrew/bin/adb"]
        ))
        #expect(failure.indicatesAbsentSDK(environment: environment, directoryExists: { _ in false }))
    }
}
