import Foundation
import TrailRuntime

public struct AndroidRunnerInstallTarget: Sendable, Hashable {
    public let serial: String
    public let bootIdentity: String
    /// What tells two launches of one device apart when their `bootIdentity` does not: an Emulator
    /// restored from a snapshot reports the boot ID saved with it, while its disk is the saved
    /// one, so an install made in an earlier launch is gone. Nil for a device that always boots.
    public let launchIdentity: String?

    public init(serial: String, bootIdentity: String, launchIdentity: String? = nil) throws {
        guard !serial.isEmpty, !bootIdentity.isEmpty else {
            throw TrailError(
                code: .invalidArgument,
                message: "Android Runner installation requires a device serial and boot identity."
            )
        }
        self.serial = serial
        self.bootIdentity = bootIdentity
        self.launchIdentity = launchIdentity
    }
}

public struct AndroidRunnerInstallReceipt: Sendable, Hashable {
    public enum Outcome: String, Sendable, Hashable {
        case alreadyInstalled
        case installed
        case reinstalledAfterSignatureConflict
    }

    public let target: AndroidRunnerInstallTarget
    public let artifactGeneration: String
    public let versionCode: Int
    public let outcome: Outcome

    public init(
        target: AndroidRunnerInstallTarget,
        artifactGeneration: String,
        versionCode: Int,
        outcome: Outcome
    ) {
        self.target = target
        self.artifactGeneration = artifactGeneration
        self.versionCode = versionCode
        self.outcome = outcome
    }
}

public enum AndroidRunnerInstallerError: Error, Sendable, Hashable {
    case probeFailed(SafeDiagnostic)
    case installFailed(SafeDiagnostic)
    case uninstallFailed(SafeDiagnostic)

    public var diagnostic: SafeDiagnostic {
        switch self {
        case let .probeFailed(diagnostic): diagnostic
        case let .installFailed(diagnostic): diagnostic
        case let .uninstallFailed(diagnostic): diagnostic
        }
    }
}

extension AndroidRunnerInstallerError: CustomStringConvertible {
    public var description: String { diagnostic.message }
}

public protocol AndroidRunnerInstalling: Sendable {
    func ensureInstalled(
        artifact: AndroidRunnerArtifact,
        target: AndroidRunnerInstallTarget,
        adbExecutable: String,
        timeoutNanoseconds: UInt64,
        forceReinstall: Bool
    ) async throws -> AndroidRunnerInstallReceipt

    func invalidate(serial: String) async
}

public extension AndroidRunnerInstalling {
    func ensureInstalled(
        artifact: AndroidRunnerArtifact,
        target: AndroidRunnerInstallTarget,
        adbExecutable: String,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidRunnerInstallReceipt {
        try await ensureInstalled(
            artifact: artifact,
            target: target,
            adbExecutable: adbExecutable,
            timeoutNanoseconds: timeoutNanoseconds,
            forceReinstall: false
        )
    }
}

/// Keeps install probes off the hot path while fencing the cache by the emulator's real boot ID.
public actor AndroidRunnerInstaller: AndroidRunnerInstalling {
    private struct InstallKey: Hashable {
        let serial: String
        let bootIdentity: String
        let launchIdentity: String?
        let artifactGeneration: String
        let user: AndroidDeviceUser
    }

    private enum InstalledPackageState: Equatable {
        case absent
        case installed(versionCode: Int?)
    }

    /// What `pm`/`cmd package` print when the shell may not cross into the user.
    private static let userAccessDeniedMarker = "does not have permission to access user"

    private let commandExecutor: any AndroidCommandExecuting
    private var installed: Set<InstallKey> = []

    public init(commandExecutor: any AndroidCommandExecuting) {
        self.commandExecutor = commandExecutor
    }

    public func ensureInstalled(
        artifact: AndroidRunnerArtifact,
        target: AndroidRunnerInstallTarget,
        adbExecutable: String,
        timeoutNanoseconds: UInt64,
        forceReinstall: Bool
    ) async throws -> AndroidRunnerInstallReceipt {
        let manifest = artifact.manifest
        // One `am get-current-user` per ensure: the package commands below must name the user the
        // phone runs (Secure Folder / work profile make the shell's default user a forbidden one).
        let user = await AndroidDeviceUser.resolve(
            adbPath: adbExecutable,
            serial: target.serial,
            executor: commandExecutor
        )
        let key = InstallKey(
            serial: target.serial,
            bootIdentity: target.bootIdentity,
            launchIdentity: target.launchIdentity,
            artifactGeneration: manifest.artifactGeneration,
            user: user
        )
        if !forceReinstall, installed.contains(key) {
            return receipt(.alreadyInstalled, artifact: artifact, target: target)
        }

        if !forceReinstall {
            let state = try await probeInstalledPackage(
                serial: target.serial,
                applicationID: manifest.applicationID,
                user: user,
                adbExecutable: adbExecutable,
                timeoutNanoseconds: min(timeoutNanoseconds, 5_000_000_000)
            )
            if case let .installed(versionCode) = state {
                let versionIsCompatible = versionCode.map { $0 >= manifest.versionCode } ?? true
                guard versionIsCompatible else {
                    return try await install(
                        artifact: artifact,
                        target: target,
                        adbExecutable: adbExecutable,
                        timeoutNanoseconds: timeoutNanoseconds,
                        key: key
                    )
                }
                // The app's own metadata provider is self-reported (the debug signing key is public,
                // so any app can claim the package name): the bytes on the device are what count. One
                // round trip, once per boot and artifact (the `installed` cache above), compared
                // with the digest the materializer already verified for the host artifact.
                let installedDigest = try await probeInstalledDigest(
                    serial: target.serial,
                    applicationID: manifest.applicationID,
                    user: user,
                    adbExecutable: adbExecutable,
                    timeoutNanoseconds: min(timeoutNanoseconds, 5_000_000_000)
                )
                if installedDigest == manifest.apkSHA256.lowercased() {
                    installed.insert(key)
                    return receipt(.alreadyInstalled, artifact: artifact, target: target)
                }
                debugLog(
                    "Android Runner installed APK digest does not match the artifact; reinstalling"
                )
            }
        }

        return try await install(
            artifact: artifact,
            target: target,
            adbExecutable: adbExecutable,
            timeoutNanoseconds: timeoutNanoseconds,
            key: key
        )
    }

    private func install(
        artifact: AndroidRunnerArtifact,
        target: AndroidRunnerInstallTarget,
        adbExecutable: String,
        timeoutNanoseconds: UInt64,
        key: InstallKey
    ) async throws -> AndroidRunnerInstallReceipt {
        let manifest = artifact.manifest
        let install = try await runADB(
            executable: adbExecutable,
            arguments: [
                "-s", target.serial,
                "install",
            ] + key.user.arguments + [
                "-r", "-t", "-d",
                artifact.apkURL.path,
            ],
            timeoutNanoseconds: timeoutNanoseconds
        )
        if install.termination.succeeded {
            installed.insert(key)
            return receipt(.installed, artifact: artifact, target: target)
        }

        let combinedOutput = install.standardOutput + "\n" + install.standardError
        guard combinedOutput.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") else {
            throw installError(result: install, target: target, manifest: manifest)
        }

        // A stable signing key (one per machine locally, the release key in CI) normally makes this
        // unreachable. One uninstall/reinstall is safe because this package belongs exclusively to
        // Trail Runner, never to the app under test.
        let uninstall = try await runADB(
            executable: adbExecutable,
            arguments: ["-s", target.serial, "uninstall"] + key.user.arguments + [manifest.applicationID],
            timeoutNanoseconds: min(timeoutNanoseconds, 30_000_000_000)
        )
        guard uninstall.termination.succeeded else {
            throw AndroidRunnerInstallerError.uninstallFailed(
                commandDiagnostic(
                    code: "android_runner_uninstall_failed",
                    message: "The incompatible Android Runner package could not be removed.",
                    result: uninstall,
                    target: target,
                    applicationID: manifest.applicationID
                )
            )
        }

        let retry = try await runADB(
            executable: adbExecutable,
            arguments: [
                "-s", target.serial,
                "install",
            ] + key.user.arguments + [
                "-r", "-t", "-d",
                artifact.apkURL.path,
            ],
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard retry.termination.succeeded else {
            throw installError(result: retry, target: target, manifest: manifest)
        }
        installed.insert(key)
        return receipt(
            .reinstalledAfterSignatureConflict,
            artifact: artifact,
            target: target
        )
    }

    public func invalidate(serial: String) {
        installed = Set(installed.filter { $0.serial != serial })
    }

    private func probeInstalledPackage(
        serial: String,
        applicationID: String,
        user: AndroidDeviceUser,
        adbExecutable: String,
        timeoutNanoseconds: UInt64
    ) async throws -> InstalledPackageState {
        let target = try AndroidRunnerInstallTarget(serial: serial, bootIdentity: "probe")
        let versionProbe = try await runADB(
            executable: adbExecutable,
            arguments: ["-s", serial] + AndroidShellCommand(
                ["cmd", "package", "list", "packages"] + user.words
                    + ["--show-versioncode", .value(applicationID)]
            ).adbArguments,
            timeoutNanoseconds: timeoutNanoseconds
        )
        if versionProbe.termination.succeeded {
            return parsePackageList(versionProbe.standardOutput, applicationID: applicationID)
        }

        // `cmd package ... --show-versioncode` is unavailable on some otherwise supported API
        // levels. The fallback distinguishes absence from probe transport failure; unknown version
        // intentionally causes a reinstall instead of a false cache hit.
        let fallback = try await runADB(
            executable: adbExecutable,
            arguments: ["-s", serial] + AndroidShellCommand(
                ["pm", "list", "packages"] + user.words + [.value(applicationID)]
            ).adbArguments,
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard fallback.termination.succeeded else {
            // The shell may not act on this user at all (Secure Folder, a work profile): say so
            // instead of the generic probe failure, because no retry will help.
            let denied = [versionProbe, fallback].contains {
                ($0.standardOutput + "\n" + $0.standardError).contains(Self.userAccessDeniedMarker)
            }
            if denied {
                throw AndroidRunnerInstallerError.probeFailed(
                    commandDiagnostic(
                        code: "android_runner_user_access_denied",
                        message: "The Android shell is not allowed to manage apps for user \(user.id) "
                            + "(a second user such as Secure Folder or a work profile blocks it).",
                        result: fallback,
                        target: target,
                        applicationID: applicationID,
                        extraFields: [.init(key: "androidUser", value: String(user.id))]
                    )
                )
            }
            throw AndroidRunnerInstallerError.probeFailed(
                commandDiagnostic(
                    code: "android_runner_install_probe_failed",
                    message: "The installed Android Runner version could not be probed.",
                    result: fallback,
                    target: target,
                    applicationID: applicationID
                )
            )
        }
        return parsePackageList(fallback.standardOutput, applicationID: applicationID)
    }

    /// SHA-256 of the installed `base.apk`, read on the device (`pm path` + `sha256sum`, one shell
    /// round trip). Nil when it cannot be read: the caller then reinstalls rather than trust it.
    private func probeInstalledDigest(
        serial: String,
        applicationID: String,
        user: AndroidDeviceUser,
        adbExecutable: String,
        timeoutNanoseconds: UInt64
    ) async throws -> String? {
        let script = "f=$(pm path --user \(user.id) \(AndroidShell.quoteUnlessPlain(applicationID))"
            + " | sed -n 's|^package:||p' | grep '/base\\.apk$' | head -n 1);"
            + " [ -n \"$f\" ] && sha256sum \"$f\""
        let shell = AndroidShellCommand("sh", "-c", .value(script))
        let result = try await runADB(
            executable: adbExecutable,
            arguments: ["-s", serial] + shell.adbArguments,
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard result.termination.succeeded else {
            debugLog("Android Runner installed APK digest unavailable; reinstall required")
            return nil
        }
        let digest = result.standardOutput
            .split(whereSeparator: { $0.isWhitespace })
            .first
            .map { String($0).lowercased() }
        guard let digest, digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else {
            debugLog("Android Runner installed APK digest malformed; reinstall required")
            return nil
        }
        return digest
    }

    private func parsePackageList(
        _ output: String,
        applicationID: String
    ) -> InstalledPackageState {
        for rawLine in output.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = "package:\(applicationID)"
            guard line == prefix || line.hasPrefix(prefix + " ") else { continue }
            guard let range = line.range(of: "versionCode:") else {
                return .installed(versionCode: nil)
            }
            let suffix = line[range.upperBound...]
            let digits = suffix.prefix(while: { $0.isNumber })
            return .installed(versionCode: Int(digits))
        }
        return .absent
    }

    private func runADB(
        executable: String,
        arguments: [String],
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        do {
            return try await commandExecutor.run(
                AndroidCommand(executable: executable, arguments: arguments),
                timeoutNanoseconds: timeoutNanoseconds
            )
        } catch let error as AndroidCommandExecutionError {
            throw AndroidRunnerInstallerError.installFailed(
                SafeDiagnostic(
                    code: "android_runner_adb_execution_failed",
                    message: "An ADB command required by Android Runner installation failed.",
                    fields: [
                        .init(key: "executorCode", value: error.diagnostic.code),
                        .init(key: "causeType", value: String(reflecting: type(of: error))),
                    ]
                )
            )
        } catch {
            throw AndroidRunnerInstallerError.installFailed(
                SafeDiagnostic(
                    code: "android_runner_adb_execution_failed",
                    message: "An ADB command required by Android Runner installation failed.",
                    fields: [.init(key: "causeType", value: String(reflecting: type(of: error)))]
                )
            )
        }
    }

    private func installError(
        result: AndroidCommandResult,
        target: AndroidRunnerInstallTarget,
        manifest: AndroidRunnerArtifactManifest
    ) -> AndroidRunnerInstallerError {
        .installFailed(
            commandDiagnostic(
                code: "android_runner_install_failed",
                message: "The Android Runner APK could not be installed.",
                result: result,
                target: target,
                applicationID: manifest.applicationID
            )
        )
    }

    private func commandDiagnostic(
        code: String,
        message: String,
        result: AndroidCommandResult,
        target: AndroidRunnerInstallTarget,
        applicationID: String,
        extraFields: [DiagnosticField] = []
    ) -> SafeDiagnostic {
        let termination: String
        switch result.termination {
        case let .exited(status): termination = "exit:\(status)"
        case let .signaled(signal): termination = "signal:\(signal)"
        }
        return SafeDiagnostic(
            code: code,
            message: message,
            fields: [
                .init(key: "deviceSerial", value: target.serial),
                .init(key: "applicationID", value: applicationID),
                .init(key: "termination", value: termination),
            ] + extraFields
        )
    }

    private func receipt(
        _ outcome: AndroidRunnerInstallReceipt.Outcome,
        artifact: AndroidRunnerArtifact,
        target: AndroidRunnerInstallTarget
    ) -> AndroidRunnerInstallReceipt {
        AndroidRunnerInstallReceipt(
            target: target,
            artifactGeneration: artifact.manifest.artifactGeneration,
            versionCode: artifact.manifest.versionCode,
            outcome: outcome
        )
    }

    private func debugLog(_ message: String) {
        AndroidLog.runnerArtifact.debug("\(message, privacy: .private)")
    }
}
