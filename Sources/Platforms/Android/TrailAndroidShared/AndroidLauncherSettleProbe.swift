import Foundation

/// Reads whether a booted Android guest has put its Home (launcher) in front. `sys.boot_completed`
/// flips before that: an `app launch` issued in the gap starts the app and the launcher then
/// resumes over it, so every element action answers `application_not_foreground`.
///
/// Two reads, both through the activity and package managers: the Home package
/// (`cmd package resolve-activity` for the HOME category) and the package of the activity
/// resumed now (`dumpsys activity activities`). Settled means they are the same package.
package struct AndroidLauncherSettleProbe: Sendable {
    package enum Observation: Sendable, Hashable {
        /// The Home package is the one resumed.
        case settled
        /// Something else is resumed (boot animation tail, setup wizard, a crashed launcher).
        case notSettled(resumedPackage: String)
        /// The guest answered in a shape this probe cannot read; the caller does not wait on it.
        case unobservable
    }

    static func homeArguments(user: AndroidDeviceUser) -> [String] {
        AndroidShellCommand(
            ["cmd", "package", "resolve-activity"] + user.words + [
                "--brief",
                "-a", "android.intent.action.MAIN", "-c", "android.intent.category.HOME",
            ]
        ).adbArguments
    }
    static let resumedArguments = [
        "shell", "dumpsys activity activities | grep -E 'topResumedActivity|ResumedActivity'",
    ]

    let adbPath: String
    let serial: String
    let executor: any AndroidCommandExecuting
    let commandTimeoutNanoseconds: UInt64
    private let userResolver = AndroidDeviceUserResolver()

    package init(
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting,
        commandTimeoutNanoseconds: UInt64
    ) {
        self.adbPath = adbPath
        self.serial = serial
        self.executor = executor
        self.commandTimeoutNanoseconds = commandTimeoutNanoseconds
    }

    package func observe() async throws -> Observation {
        let user = await userResolver.current(adbPath: adbPath, serial: serial, executor: executor)
        let home = try await run(Self.homeArguments(user: user))
        guard home.termination.succeeded,
              let homePackage = Self.homePackage(from: home.standardOutput)
        else { return .unobservable }
        let resumed = try await run(Self.resumedArguments)
        guard resumed.termination.succeeded,
              let resumedPackage = Self.resumedPackage(from: resumed.standardOutput)
        else { return .unobservable }
        return resumedPackage == homePackage ? .settled : .notSettled(resumedPackage: resumedPackage)
    }

    private func run(_ arguments: [String]) async throws -> AndroidCommandResult {
        try await executor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial] + arguments,
                outputLimitBytes: 256 * 1_024
            ),
            timeoutNanoseconds: commandTimeoutNanoseconds
        )
    }

    /// `--brief` prints `priority=0 preferredOrder=0 match=...` then `package/.Activity`.
    static func homePackage(from output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            if let package = package(ofComponent: line.trimmingCharacters(in: .whitespaces)) {
                return package
            }
        }
        return nil
    }

    /// `topResumedActivity=ActivityRecord{abc u0 pkg/.Activity t12}` (Android 10+) or
    /// `mResumedActivity: ActivityRecord{abc u0 pkg/.Activity t12}`; the first one wins.
    static func resumedPackage(from output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) where line.contains("ActivityRecord{") {
            for token in line.split(whereSeparator: \.isWhitespace) {
                if let package = package(ofComponent: String(token)) { return package }
            }
        }
        return nil
    }

    private static func package(ofComponent token: String) -> String? {
        guard let slash = token.firstIndex(of: "/"), slash != token.startIndex else { return nil }
        let package = token[..<slash]
        guard package.contains("."),
              package.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" })
        else { return nil }
        return String(package)
    }
}
