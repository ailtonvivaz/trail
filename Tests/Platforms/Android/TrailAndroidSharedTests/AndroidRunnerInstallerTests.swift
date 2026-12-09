import Foundation
import Testing

@testable import TrailAndroidShared

@Suite("Android Runner installer")
struct AndroidRunnerInstallerTests {
    @Test("An installed compatible version stays hot for the same boot generation")
    func compatibleInstallStaysHot() async throws {
        let executor = QueueAndroidCommandExecutor(results: [
            .success(stdout: "package:app.vivaz.trail.runner versionCode:12\n"),
            .success(stdout: Self.digestOutput),
        ])
        let installer = AndroidRunnerInstaller(commandExecutor: executor)
        let artifact = try Self.artifact(versionCode: 10)
        let target = try AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot-a")

        let first = try await installer.ensureInstalled(
            artifact: artifact,
            target: target,
            adbExecutable: "/sdk/adb",
            timeoutNanoseconds: 60_000_000_000
        )
        let second = try await installer.ensureInstalled(
            artifact: artifact,
            target: target,
            adbExecutable: "/sdk/adb",
            timeoutNanoseconds: 60_000_000_000
        )

        #expect(first.outcome == .alreadyInstalled)
        #expect(second.outcome == .alreadyInstalled)
        #expect(await executor.commands.count == 2)
    }

    @Test("A new boot identity re-probes instead of inheriting a stale warm cache")
    func rebootInvalidatesWarmAssumption() async throws {
        let executor = QueueAndroidCommandExecutor(results: [
            .success(stdout: "package:app.vivaz.trail.runner versionCode:10\n"),
            .success(stdout: Self.digestOutput),
            .success(stdout: "package:app.vivaz.trail.runner versionCode:10\n"),
            .success(stdout: Self.digestOutput),
        ])
        let installer = AndroidRunnerInstaller(commandExecutor: executor)
        let artifact = try Self.artifact(versionCode: 10)

        _ = try await installer.ensureInstalled(
            artifact: artifact,
            target: AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot-a"),
            adbExecutable: "adb",
            timeoutNanoseconds: 60_000_000_000
        )
        _ = try await installer.ensureInstalled(
            artifact: artifact,
            target: AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot-b"),
            adbExecutable: "adb",
            timeoutNanoseconds: 60_000_000_000
        )

        #expect(await executor.commands.count == 4)
    }

    @Test("A snapshot restore keeps the boot identity but a new launch identity re-probes")
    func restoreInvalidatesWarmAssumption() async throws {
        let executor = QueueAndroidCommandExecutor(results: [
            .success(stdout: "package:app.vivaz.trail.runner versionCode:10\n"),
            .success(stdout: Self.digestOutput),
            .success(stdout: ""),
            .success(stdout: "Success\n"),
        ])
        let installer = AndroidRunnerInstaller(commandExecutor: executor)
        let artifact = try Self.artifact(versionCode: 10)

        let first = try await installer.ensureInstalled(
            artifact: artifact,
            target: AndroidRunnerInstallTarget(
                serial: "emulator-5554", bootIdentity: "boot-a", launchIdentity: "100"
            ),
            adbExecutable: "adb",
            timeoutNanoseconds: 60_000_000_000
        )
        // Same boot ID, another Emulator process: the restored disk has no Runner.
        let second = try await installer.ensureInstalled(
            artifact: artifact,
            target: AndroidRunnerInstallTarget(
                serial: "emulator-5554", bootIdentity: "boot-a", launchIdentity: "200"
            ),
            adbExecutable: "adb",
            timeoutNanoseconds: 60_000_000_000
        )

        #expect(first.outcome == .alreadyInstalled)
        #expect(second.outcome == .installed)
    }

    @Test("A missing package installs with structured argv and preserves a spaced APK path")
    func installsMissingPackage() async throws {
        let executor = QueueAndroidCommandExecutor(results: [
            .success(stdout: ""),
            .success(stdout: "Success\n"),
        ])
        let installer = AndroidRunnerInstaller(commandExecutor: executor)
        let artifact = try Self.artifact(
            versionCode: 10,
            rootPath: "/tmp/Trail Runner Artifact"
        )
        let target = try AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot")

        let receipt = try await installer.ensureInstalled(
            artifact: artifact,
            target: target,
            adbExecutable: "/sdk/platform tools/adb",
            timeoutNanoseconds: 60_000_000_000
        )
        let commands = await executor.commands

        #expect(receipt.outcome == .installed)
        #expect(commands.count == 2)
        #expect(commands[1].executable == "/sdk/platform tools/adb")
        #expect(
            commands[1].arguments == [
                "-s", "emulator-5554", "install", "--user", "0", "-r", "-t", "-d",
                "/tmp/Trail Runner Artifact/runner.apk",
            ]
        )
    }

    @Test("A signature conflict performs one owned-package uninstall and one retry")
    func recoversSignatureConflictOnce() async throws {
        let executor = QueueAndroidCommandExecutor(results: [
            .success(stdout: ""),
            .failure(stderr: "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]"),
            .success(stdout: "Success\n"),
            .success(stdout: "Success\n"),
        ])
        let installer = AndroidRunnerInstaller(commandExecutor: executor)
        let artifact = try Self.artifact(versionCode: 10)
        let target = try AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot")

        let receipt = try await installer.ensureInstalled(
            artifact: artifact,
            target: target,
            adbExecutable: "adb",
            timeoutNanoseconds: 60_000_000_000
        )
        let commands = await executor.commands

        #expect(receipt.outcome == .reinstalledAfterSignatureConflict)
        #expect(commands.count == 4)
        #expect(
            commands[2].arguments
                == ["-s", "emulator-5554", "uninstall", "--user", "0", "app.vivaz.trail.runner"]
        )
        #expect(commands[3].arguments == commands[1].arguments)
    }

    @Test("Unsupported version probing falls back and unknown versions reinstall")
    func probeFallback() async throws {
        let executor = QueueAndroidCommandExecutor(results: [
            .failure(stderr: "Unknown option --show-versioncode"),
            .success(stdout: "package:app.vivaz.trail.runner\n"),
            .success(stdout: String(repeating: "b", count: 64) + "  /data/app/x/base.apk\n"),
            .success(stdout: "Success\n"),
        ])
        let installer = AndroidRunnerInstaller(commandExecutor: executor)
        let target = try AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot")

        let receipt = try await installer.ensureInstalled(
            artifact: Self.artifact(versionCode: 10),
            target: target,
            adbExecutable: "adb",
            timeoutNanoseconds: 60_000_000_000
        )
        let commands = await executor.commands

        #expect(receipt.outcome == .installed)
        #expect(
            commands[1].arguments
                == [
                    "-s", "emulator-5554", "shell", "pm", "list", "packages",
                    "--user", "0", "app.vivaz.trail.runner",
                ]
        )
        #expect(commands[2].arguments.prefix(5) == ["-s", "emulator-5554", "shell", "sh", "-c"])
    }

    @Test("Matching version with a different installed APK digest is reinstalled")
    func versionAloneNeverProvesArtifactIdentity() async throws {
        let executor = QueueAndroidCommandExecutor(results: [
            .success(stdout: "package:app.vivaz.trail.runner versionCode:10\n"),
            .success(stdout: String(repeating: "c", count: 64) + "  /data/app/x/base.apk\n"),
            .success(stdout: "Success\n"),
        ])
        let installer = AndroidRunnerInstaller(commandExecutor: executor)

        let receipt = try await installer.ensureInstalled(
            artifact: Self.artifact(versionCode: 10),
            target: AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot"),
            adbExecutable: "adb",
            timeoutNanoseconds: 60_000_000_000
        )

        #expect(receipt.outcome == .installed)
        #expect(await executor.commands.count == 3)
    }

    @Test("An unreadable or malformed installed digest reinstalls instead of trusting the app")
    func unreadableDigestReinstalls() async throws {
        for digestResult in [
            AndroidCommandResult.failure(stderr: "sha256sum: not found"),
            AndroidCommandResult.success(stdout: "not-a-digest\n"),
            AndroidCommandResult.success(stdout: ""),
        ] {
            let executor = QueueAndroidCommandExecutor(results: [
                .success(stdout: "package:app.vivaz.trail.runner versionCode:10\n"),
                digestResult,
                .success(stdout: "Success\n"),
            ])
            let receipt = try await AndroidRunnerInstaller(commandExecutor: executor).ensureInstalled(
                artifact: Self.artifact(versionCode: 10),
                target: AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot"),
                adbExecutable: "adb",
                timeoutNanoseconds: 60_000_000_000
            )
            #expect(receipt.outcome == .installed)
        }
    }

    @Test("The digest probe is one quoted shell word, reads base.apk and runs once per boot")
    func digestProbeShape() async throws {
        let executor = QueueAndroidCommandExecutor(results: [
            .success(stdout: "package:app.vivaz.trail.runner versionCode:10\n"),
            .success(stdout: Self.digestOutput),
        ])
        let installer = AndroidRunnerInstaller(commandExecutor: executor)
        let artifact = try Self.artifact(versionCode: 10)
        let target = try AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot")
        for _ in 0 ..< 3 {
            _ = try await installer.ensureInstalled(
                artifact: artifact, target: target, adbExecutable: "adb", timeoutNanoseconds: 60_000_000_000
            )
        }
        let commands = await executor.commands
        #expect(commands.count == 2)
        let probe = commands[1].arguments
        #expect(probe.count == 6)
        #expect(probe[5].contains("pm path --user 0 app.vivaz.trail.runner"))
        #expect(probe[5].contains("sha256sum"))
        #expect(probe[5].hasPrefix("'") && probe[5].hasSuffix("'"))
    }

    @Test("A secondary current user is named in the probe, the install and the uninstall")
    func currentUserReachesEveryPackageCommand() async throws {
        let executor = QueueAndroidCommandExecutor(
            results: [
                .success(stdout: ""),
                .failure(stderr: "Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE]"),
                .success(stdout: "Success\n"),
                .success(stdout: "Success\n"),
            ],
            currentUser: "10\n"
        )
        let installer = AndroidRunnerInstaller(commandExecutor: executor)

        _ = try await installer.ensureInstalled(
            artifact: Self.artifact(versionCode: 10),
            target: AndroidRunnerInstallTarget(serial: "R5CT", bootIdentity: "boot"),
            adbExecutable: "adb",
            timeoutNanoseconds: 60_000_000_000
        )
        let commands = await executor.commands

        #expect(await executor.userQueries == [["-s", "R5CT", "shell", "am", "get-current-user"]])
        #expect(
            commands[0].arguments == [
                "-s", "R5CT", "shell", "cmd", "package", "list", "packages",
                "--user", "10", "--show-versioncode", "app.vivaz.trail.runner",
            ]
        )
        #expect(commands[1].arguments.prefix(5) == ["-s", "R5CT", "install", "--user", "10"])
        #expect(
            commands[2].arguments
                == ["-s", "R5CT", "uninstall", "--user", "10", "app.vivaz.trail.runner"]
        )
        #expect(commands[3].arguments == commands[1].arguments)
    }

    @Test("A user the shell may not access is a distinct diagnostic, not a generic probe failure")
    func userAccessDeniedDiagnostic() async throws {
        let denied = "java.lang.SecurityException: Shell does not have permission to access user 150"
        let executor = QueueAndroidCommandExecutor(
            results: [.failure(stderr: denied), .failure(stderr: denied)],
            currentUser: "150\n"
        )
        let installer = AndroidRunnerInstaller(commandExecutor: executor)

        do {
            _ = try await installer.ensureInstalled(
                artifact: Self.artifact(versionCode: 10),
                target: AndroidRunnerInstallTarget(serial: "R5CT", bootIdentity: "boot"),
                adbExecutable: "adb",
                timeoutNanoseconds: 60_000_000_000
            )
            Issue.record("Expected the user access diagnostic")
        } catch let error as AndroidRunnerInstallerError {
            #expect(error.diagnostic.code == "android_runner_user_access_denied")
            #expect(error.diagnostic.fields.contains { $0.key == "androidUser" && $0.value == "150" })
        }
    }

    @Test("Any other probe failure keeps the generic diagnostic")
    func otherProbeFailureStaysGeneric() async throws {
        let executor = QueueAndroidCommandExecutor(results: [
            .failure(stderr: "error: closed"), .failure(stderr: "error: closed"),
        ])
        do {
            _ = try await AndroidRunnerInstaller(commandExecutor: executor).ensureInstalled(
                artifact: Self.artifact(versionCode: 10),
                target: AndroidRunnerInstallTarget(serial: "R5CT", bootIdentity: "boot"),
                adbExecutable: "adb",
                timeoutNanoseconds: 60_000_000_000
            )
            Issue.record("Expected the probe failure")
        } catch let error as AndroidRunnerInstallerError {
            #expect(error.diagnostic.code == "android_runner_install_probe_failed")
        }
    }

    @Test("Transport failure is surfaced as a typed safe diagnostic")
    func typedExecutionFailure() async throws {
        let executor = QueueAndroidCommandExecutor(errors: [
            AndroidCommandExecutionError.timedOut(
                AndroidCommandExecutionDiagnostic(
                    code: "android_command_timed_out",
                    executable: "adb",
                    message: "timed out",
                    cause: "sensitive-details"
                )
            ),
        ])
        let installer = AndroidRunnerInstaller(commandExecutor: executor)

        do {
            _ = try await installer.ensureInstalled(
                artifact: Self.artifact(versionCode: 10),
                target: AndroidRunnerInstallTarget(serial: "emulator-5554", bootIdentity: "boot"),
                adbExecutable: "adb",
                timeoutNanoseconds: 60_000_000_000
            )
            Issue.record("Expected ADB failure")
        } catch let error as AndroidRunnerInstallerError {
            #expect(error.diagnostic.code == "android_runner_adb_execution_failed")
            #expect(!error.diagnostic.fields.contains { $0.value.contains("sensitive-details") })
        }
    }

    private static func artifact(
        versionCode: Int,
        rootPath: String = "/tmp/android-runner"
    ) throws -> AndroidRunnerArtifact {
        let identities = AndroidRunnerArtifactIdentities.approved
        return AndroidRunnerArtifact(
            rootDirectory: URL(fileURLWithPath: rootPath, isDirectory: true),
            manifest: AndroidRunnerArtifactManifest(
                artifactGeneration: "generation-\(versionCode)",
                buildIdentity: "build-\(versionCode)",
                applicationID: identities.applicationID,
                instrumentationRunner: identities.instrumentationRunner,
                metadataProviderAuthority: identities.metadataProviderAuthority,
                protocolMajor: identities.protocolMajor,
                protocolMinor: identities.protocolMinor,
                versionCode: versionCode,
                versionName: "1.0.\(versionCode)",
                apk: "runner.apk",
                apkSHA256: String(repeating: "a", count: 64)
            ),
            cacheIdentity: "cache-\(versionCode)"
        )
    }

    private static let digestOutput = String(repeating: "a", count: 64) + "  /data/app/~~x/app.vivaz.trail.runner-y/base.apk\n"
}

private actor QueueAndroidCommandExecutor: AndroidCommandExecuting {
    private var queue: [Result<AndroidCommandResult, any Error>]
    private(set) var commands: [AndroidCommand] = []
    /// `am get-current-user` asks, answered here and kept out of `commands` and the queue.
    private(set) var userQueries: [[String]] = []
    private let currentUser: String

    init(results: [AndroidCommandResult], currentUser: String = "0\n") {
        queue = results.map { .success($0) }
        self.currentUser = currentUser
    }

    init(errors: [any Error], currentUser: String = "0\n") {
        queue = errors.map { .failure($0) }
        self.currentUser = currentUser
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        if command.arguments.suffix(2) == ["am", "get-current-user"] {
            userQueries.append(command.arguments)
            return .success(stdout: currentUser)
        }
        commands.append(command)
        guard !queue.isEmpty else {
            throw TestExecutorError.unexpectedCommand
        }
        return try queue.removeFirst().get()
    }
}

private enum TestExecutorError: Error {
    case unexpectedCommand
}

private extension AndroidCommandResult {
    static func success(stdout: String = "", stderr: String = "") -> Self {
        Self(termination: .exited(0), standardOutput: stdout, standardError: stderr)
    }

    static func failure(stdout: String = "", stderr: String = "") -> Self {
        Self(termination: .exited(1), standardOutput: stdout, standardError: stderr)
    }
}
