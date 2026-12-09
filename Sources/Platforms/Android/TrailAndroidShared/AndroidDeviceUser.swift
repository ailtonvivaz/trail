import Foundation

/// The Android user the shell commands that target an app act on.
///
/// `adb shell` runs as the `shell` user, which Android lets act only on a user it is allowed to
/// cross into. A phone with a second running user (Samsung Secure Folder is user 150, a work
/// profile is another) answers every package command without `--user` with
/// `SecurityException: Shell does not have permission to access user 150`. Naming the device's
/// current user in every package and activity command avoids the cross-user check.
package struct AndroidDeviceUser: Sendable, Hashable {
    /// The primary user; what an emulator or a phone without other users runs.
    package static let owner = AndroidDeviceUser(id: 0)

    package let id: Int

    package init(id: Int) {
        self.id = id
    }

    /// `--user <current user>` for a script that runs on the device, where the user is read there
    /// (`am get-current-user`, user 0 when it prints nothing): for the one-round-trip probe
    /// scripts that cannot ask the host first.
    package static let deviceScriptFlag = "--user \"$(am get-current-user 2>/dev/null || echo 0)\""

    /// `--user N` as two adb arguments (for `adb install`, `adb uninstall`).
    package var arguments: [String] {
        ["--user", String(id)]
    }

    /// `--user N` as shell words, built here so no caller writes the flag by hand.
    package var words: [AndroidShellCommand.Word] {
        ["--user", .literal(String(id))]
    }

    /// `am get-current-user` prints the id and a newline; anything else is not an id.
    package static func parse(_ output: String) -> AndroidDeviceUser? {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber),
              let id = Int(text)
        else { return nil }
        return AndroidDeviceUser(id: id)
    }

    /// Asks the device for its current user; nil when it cannot answer (the cause goes to the
    /// debug log, never a silent catch).
    package static func query(
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting
    ) async -> AndroidDeviceUser? {
        do {
            let result = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial] + AndroidShellCommand("am", "get-current-user").adbArguments
                ),
                timeoutNanoseconds: 5_000_000_000
            )
            guard result.termination.succeeded else {
                AndroidLog.device.debug(
                    "android_current_user_failed termination=\(String(describing: result.termination), privacy: .private)"
                )
                return nil
            }
            guard let user = parse(result.standardOutput) else {
                AndroidLog.device.debug(
                    "android_current_user_malformed outputBytes=\(result.standardOutput.utf8.count, privacy: .public)"
                )
                return nil
            }
            return user
        } catch {
            AndroidLog.device.debug("android_current_user_error error=\(error: error)")
            return nil
        }
    }

    /// The current user, or the primary user (what every command ran as before the flag existed)
    /// when the device cannot say.
    package static func resolve(
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting
    ) async -> AndroidDeviceUser {
        await query(adbPath: adbPath, serial: serial, executor: executor) ?? .owner
    }
}

/// Resolves the device's current user once per serial and keeps the answer for the life of its
/// owner (a provider is Session-scoped, so a user switch lands with the next Session). A failed
/// query is not kept: the next command asks again instead of pinning user 0.
package actor AndroidDeviceUserResolver {
    private var usersBySerial: [String: AndroidDeviceUser] = [:]

    package init() {}

    package func current(
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting
    ) async -> AndroidDeviceUser {
        if let known = usersBySerial[serial] { return known }
        guard let user = await AndroidDeviceUser.query(
            adbPath: adbPath, serial: serial, executor: executor
        ) else { return .owner }
        usersBySerial[serial] = user
        return user
    }
}
