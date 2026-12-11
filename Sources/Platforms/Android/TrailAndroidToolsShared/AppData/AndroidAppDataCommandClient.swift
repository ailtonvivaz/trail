import Foundation
import TrailAndroidShared
import TrailLogging
import TrailRuntime
import TrailTools

struct AndroidAppDataBinaryResult: Sendable, Hashable {
    let termination: AndroidScreenshotCommandTermination
    let standardOutput: Data
    let standardError: Data
    let standardOutputTruncated: Bool
    let standardErrorTruncated: Bool
}

protocol AndroidAppDataBinaryExecuting: Sendable {
    func run(
        executable: String,
        arguments: [String],
        standardOutputLimitBytes: Int,
        standardErrorLimitBytes: Int,
        timeoutNanoseconds: UInt64,
    ) async throws -> AndroidAppDataBinaryResult
}

struct AndroidAppDataSubprocessBinaryExecutor: AndroidAppDataBinaryExecuting {
    private let executor: any AndroidScreenshotCommandExecuting

    init(
        executor: any AndroidScreenshotCommandExecuting = AndroidSubprocessScreenshotCommandExecutor(),
    ) {
        self.executor = executor
    }

    func run(
        executable: String,
        arguments: [String],
        standardOutputLimitBytes: Int,
        standardErrorLimitBytes: Int,
        timeoutNanoseconds: UInt64,
    ) async throws -> AndroidAppDataBinaryResult {
        let result = try await executor.run(
            AndroidScreenshotCommand(
                executable: executable,
                arguments: arguments,
                standardOutputLimitBytes: standardOutputLimitBytes,
                standardErrorLimitBytes: standardErrorLimitBytes,
            ),
            timeoutNanoseconds: timeoutNanoseconds,
        )
        return AndroidAppDataBinaryResult(
            termination: result.termination,
            standardOutput: result.standardOutput,
            standardError: result.standardError,
            standardOutputTruncated: result.standardOutputTruncated,
            standardErrorTruncated: result.standardErrorTruncated,
        )
    }
}

struct AndroidAppDataCommandClient: Sendable {
    private static let diagnosticLimitBytes = 256 * 1024

    let adbPath: String
    let serial: String
    let expectedBootIdentity: String
    let commandExecutor: any AndroidCommandExecuting
    let binaryExecutor: any AndroidAppDataBinaryExecuting
    let timeoutNanoseconds: UInt64

    func textResult(
        _ arguments: [String],
        outputLimitBytes: Int = 1 * 1024 * 1024,
        operation: String,
    ) async throws -> AndroidCommandResult {
        do {
            return try await commandExecutor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial] + arguments,
                    outputLimitBytes: outputLimitBytes,
                ),
                timeoutNanoseconds: max(1, timeoutNanoseconds),
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AndroidCommandExecutionError {
            switch error {
            case .timedOut:
                throw TrailError(
                    code: .timeout,
                    message: "The Android App Data command exceeded its deadline.",
                    retryable: true,
                    details: [.init(key: "operation", value: operation)],
                )
            default:
                AndroidAppDataLog.command.debug(
                    "Android App Data command failed; operation=\(operation, privacy: .private), cause=\(error: error)"
                )
                throw transportError(operation: operation)
            }
        } catch let error as TrailError {
            throw error
        } catch {
            AndroidAppDataLog.command.debug(
                "Android App Data command failed; operation=\(operation, privacy: .private), type=\(error: error), cause=\(String(describing: error), privacy: .private)"
            )
            throw transportError(operation: operation)
        }
    }

    func requireText(
        _ arguments: [String],
        outputLimitBytes: Int = 1 * 1024 * 1024,
        operation: String,
    ) async throws -> String {
        let result = try await textResult(
            arguments,
            outputLimitBytes: outputLimitBytes,
            operation: operation,
        )
        guard result.termination.succeeded else {
            if !result.standardError.isEmpty {
                AndroidAppDataLog.command.debug(
                    "Android App Data command returned a failure; operation=\(operation, privacy: .private), stderr=\(result.standardError, privacy: .private)"
                )
            }
            throw transportError(operation: operation)
        }
        return result.standardOutput
    }

    func readBinary(
        relativePath: String,
        applicationID: String,
        maximumBytes: Int = AppDataLimits.maximumFileBytes,
    ) async throws -> Data {
        try AndroidAppDataSourceToken.validateApplicationID(applicationID)
        try AndroidAppDataSourceToken.validate(relativePath)
        guard AndroidAppDataShell.isAllowedFile(relativePath) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android App Data source is outside the supported container roots.",
                details: [.init(key: "sourceId", value: relativePath)],
            )
        }
        let outputLimitBytes = min(max(1, maximumBytes), AppDataLimits.maximumFileBytes)
        do {
            let result = try await binaryExecutor.run(
                executable: adbPath,
                arguments: [
                    "-s", serial, "exec-out",
                    AndroidAppDataShell.readFileCommand(
                        applicationID: applicationID,
                        relativePath: relativePath,
                    ),
                ],
                standardOutputLimitBytes: outputLimitBytes,
                standardErrorLimitBytes: Self.diagnosticLimitBytes,
                timeoutNanoseconds: max(1, timeoutNanoseconds),
            )
            guard !result.standardOutputTruncated,
                  !result.standardErrorTruncated,
                  result.standardOutput.count <= outputLimitBytes
            else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The Android App Data source exceeds the supported read bound.",
                    details: [
                        .init(key: "sourceId", value: relativePath),
                        .init(key: "reason", value: "output_bound"),
                    ],
                )
            }
            guard result.termination.succeeded else {
                if !result.standardError.isEmpty {
                    AndroidAppDataLog.command.debug(
                        "Android App Data binary read failed; source=\(relativePath, privacy: .private), stderr=\(String(decoding: result.standardError, as: UTF8.self), privacy: .private)"
                    )
                }
                throw TrailError(
                    code: .targetNotFound,
                    message: "The requested Android App Data source is unavailable.",
                    details: [.init(key: "sourceId", value: relativePath)],
                )
            }
            return result.standardOutput
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            throw error
        } catch let error as AndroidScreenshotCommandExecutionError {
            switch error {
            case .timedOut:
                throw TrailError(
                    code: .timeout,
                    message: "The Android App Data binary read exceeded its deadline.",
                    retryable: true,
                    details: [.init(key: "sourceId", value: relativePath)],
                )
            case .outputLimitExceeded:
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The Android App Data source exceeds the supported read bound.",
                    details: [
                        .init(key: "sourceId", value: relativePath),
                        .init(key: "reason", value: "output_bound"),
                    ],
                )
            case .invalidOutputLimit, .subprocessFailed:
                AndroidAppDataLog.command.debug(
                    "Android App Data binary read could not start; source=\(relativePath, privacy: .private), cause=\(error: error)"
                )
                throw transportError(operation: "read-binary")
            }
        } catch {
            AndroidAppDataLog.command.debug(
                "Android App Data binary read failed; source=\(relativePath, privacy: .private), type=\(error: error), cause=\(String(describing: error), privacy: .private)"
            )
            throw transportError(operation: "read-binary")
        }
    }

    func remoteFileExists(relativePath: String, applicationID: String) async throws -> Bool {
        try AndroidAppDataSourceToken.validateApplicationID(applicationID)
        try AndroidAppDataSourceToken.validate(relativePath)
        guard AndroidAppDataShell.isAllowedFile(relativePath) else { return false }
        let result = try await textResult(
            [
                "shell",
                AndroidAppDataShell.fileExistsCommand(
                    applicationID: applicationID,
                    relativePath: relativePath,
                ),
            ],
            outputLimitBytes: Self.diagnosticLimitBytes,
            operation: "app-data-file-exists",
        )
        guard result.termination.succeeded else {
            if !result.standardError.isEmpty {
                AndroidAppDataLog.command.debug(
                    "Android App Data existence probe failed; source=\(relativePath, privacy: .private), stderr=\(result.standardError, privacy: .private)"
                )
            }
            throw transportError(operation: "app-data-file-exists")
        }
        switch result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "present": return true
        case "missing", "outside": return false
        default:
            throw transportError(operation: "app-data-file-exists-protocol")
        }
    }

    func listContainerDirectory(
        _ relativeDirectory: String,
        applicationID: String,
    ) async throws -> AndroidCommandResult {
        try AndroidAppDataSourceToken.validateApplicationID(applicationID)
        guard AndroidAppDataShell.allowedDirectories.contains(relativeDirectory) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android App Data directory is outside the supported container roots.",
                details: [.init(key: "sourceId", value: relativeDirectory)],
            )
        }
        return try await textResult(
            [
                "shell",
                AndroidAppDataShell.listDirectoryCommand(
                    applicationID: applicationID,
                    relativeDirectory: relativeDirectory,
                ),
            ],
            operation: "app-data-list-directory",
        )
    }

    func verifyBootFence() async throws {
        let output = try await requireText(
            ["shell", "cat", "/proc/sys/kernel/random/boot_id"],
            outputLimitBytes: 4 * 1024,
            operation: "app-data-boot-fence",
        )
        let actual = output.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !actual.isEmpty, actual == expectedBootIdentity.lowercased() else {
            throw TrailError(
                code: .deviceChanged,
                message: "The Android device changed while App Data was being read.",
                retryable: true,
                details: [
                    .init(key: "serial", value: serial),
                    .init(key: "expectedBootIdentity", value: expectedBootIdentity.lowercased()),
                    .init(key: "actualBootIdentity", value: actual),
                ],
            )
        }
    }

    private func transportError(operation: String) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "ADB could not complete the Android App Data operation.",
            retryable: true,
            details: [
                .init(key: "operation", value: operation),
                .init(key: "serial", value: serial),
            ],
        )
    }
}

enum AndroidAppDataLog {
    static let command = TrailLogger(.android, "app-data.command")
    static let reader = TrailLogger(.android, "app-data.reader")
}

enum AndroidAppDataShell {
    static let allowedDirectories: Set<String> = [
        "shared_prefs", "databases", "files/mmkv",
    ]

    static func quote(_ value: String) -> String {
        AndroidShell.quote(value)
    }

    static func isAllowedFile(_ relativePath: String) -> Bool {
        relativePath.hasPrefix("shared_prefs/")
            || relativePath.hasPrefix("databases/")
            || relativePath.hasPrefix("files/mmkv/")
    }

    static func readFileCommand(applicationID: String, relativePath: String) -> String {
        runAsShellCommand(
            applicationID: applicationID,
            script: canonicalFileScript(finalCommand: "exec cat <&3"),
            arguments: ["trail-app-data-read", relativePath],
        )
    }

    static func fileExistsCommand(applicationID: String, relativePath: String) -> String {
        runAsShellCommand(
            applicationID: applicationID,
            script: fileExistsScript(),
            arguments: ["trail-app-data-exists", relativePath],
        )
    }

    static func fileExistsScript() -> String {
        // `command exec`: a failed redirection on the special builtin `exec` ends a POSIX shell (dash
        // does), so a missing file would never reach "missing"; `command` keeps it a plain failure.
        [
            "trail_root=$(pwd -P) || exit 70",
            "trail_shell_pid=$$",
            "trail_open() { command exec 3< \"$1\"; }",
            "if ! trail_open \"$1\" 2>/dev/null; then printf \"missing\\n\"; exit 0; fi",
            "trail_fd=/proc/$trail_shell_pid/fd/3",
            "[ -e \"$trail_fd\" ] || trail_fd=/dev/fd/3",
            "trail_target=$(realpath -- \"$trail_fd\") || exit 70",
            "case \"$trail_target\" in \"$trail_root\"/shared_prefs/*|\"$trail_root\"/databases/*|\"$trail_root\"/files/mmkv/*) ;; *) printf \"outside\\n\"; exit 0 ;; esac",
            "if [ -f \"$trail_fd\" ]; then printf \"present\\n\"; else printf \"missing\\n\"; fi",
        ].joined(separator: "; ")
    }

    static func listDirectoryCommand(
        applicationID: String,
        relativeDirectory: String,
    ) -> String {
        let script = [
            "set -e",
            "trail_root=$(pwd -P)",
            "trail_shell_pid=$$",
            "trail_relative=$1",
            "case \"$trail_relative\" in shared_prefs|databases|files/mmkv) ;; *) exit 73 ;; esac",
            "exec 3< \"$trail_relative\"",
            "trail_fd=/proc/$trail_shell_pid/fd/3",
            "[ -e \"$trail_fd\" ] || trail_fd=/dev/fd/3",
            "trail_target=$(realpath -- \"$trail_fd\")",
            "[ \"$trail_target\" = \"$trail_root/$trail_relative\" ]",
            "[ -d \"$trail_fd\" ]",
            "ls -1 -- \"$trail_fd/\" | head -n \(AppDataLimits.maximumSources + 1)",
        ].joined(separator: "; ")
        return runAsShellCommand(
            applicationID: applicationID,
            script: script,
            arguments: ["trail-app-data-list", relativeDirectory],
        )
    }

    static func discoveryCommand(applicationID: String, separator: String) -> String {
        let script = [
            "trail_root=$(pwd -P)",
            "trail_shell_pid=$$",
            "trail_list() { trail_relative=$1; command exec 3< \"$trail_relative\" 2>/dev/null || return 0; trail_fd=/proc/$trail_shell_pid/fd/3; [ -e \"$trail_fd\" ] || trail_fd=/dev/fd/3; trail_target=$(realpath -- \"$trail_fd\" 2>/dev/null) || return 0; [ \"$trail_target\" = \"$trail_root/$trail_relative\" ] || return 0; [ -d \"$trail_fd\" ] || return 0; ls -1 -- \"$trail_fd/\" 2>/dev/null | head -n \(AppDataLimits.maximumSources + 1); }",
            "trail_list shared_prefs",
            "echo \(separator)",
            "trail_list databases",
            "echo \(separator)",
            "trail_list files/mmkv",
            "true",
        ].joined(separator: "; ")
        return runAsShellCommand(
            applicationID: applicationID,
            script: script,
            arguments: [],
        )
    }

    static func canonicalFileScript(finalCommand: String) -> String {
        [
            "set -e",
            "trail_root=$(pwd -P)",
            "trail_shell_pid=$$",
            "exec 3< \"$1\"",
            "trail_fd=/proc/$trail_shell_pid/fd/3",
            "[ -e \"$trail_fd\" ] || trail_fd=/dev/fd/3",
            "trail_target=$(realpath -- \"$trail_fd\")",
            "case \"$trail_target\" in \"$trail_root\"/shared_prefs/*|\"$trail_root\"/databases/*|\"$trail_root\"/files/mmkv/*) ;; *) exit 73 ;; esac",
            "[ -f \"$trail_fd\" ]",
            finalCommand,
        ].joined(separator: "; ")
    }

    private static func runAsShellCommand(
        applicationID: String,
        script: String,
        arguments: [String],
    ) -> String {
        (["run-as", quote(applicationID), "sh", "-c", quote(script)]
            + arguments.map(quote))
            .joined(separator: " ")
    }
}
