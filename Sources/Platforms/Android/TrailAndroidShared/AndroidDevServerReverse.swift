import Foundation
import TrailHost
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `adb reverse` of a React Native app's dev-server port. On the device `localhost` is the
/// device itself, not the Mac where Metro/Expo run; without the rule a dev client pointed at
/// `localhost` stops on its "development servers" screen.
///
/// One port only, the one the app in use names (`applicationDevServer`), when Trail launches it,
/// opens its dev client by URL or looks for its inspector: each rule lets every app on the device
/// reach that port of the Mac, so no fixed set of ports (8000-8004, 8080-8084) is opened at Session
/// start, on the emulator too.
///
/// Best effort by design: a release build or an app without Metro needs none of it, so a rule
/// that fails is a debug line with its serial, port and cause, never a failed operation.
public enum AndroidDevServerReverse {
    /// Bounds one `adb reverse`; the rules run in parallel, so this bounds them all.
    static let commandTimeoutNanoseconds: UInt64 = 5_000_000_000

    /// The dev server one debuggable app points at, and whether it reaches it through the phone's
    /// loopback (only then does it need an `adb reverse` rule).
    public struct ApplicationDevServer: Hashable, Sendable {
        public let host: String
        public let port: UInt16

        public init(host: String, port: UInt16) {
            self.host = host
            self.port = port
        }

        /// `localhost` / `127.0.0.1` on the phone: the Mac is reached only through `adb reverse`.
        public var needsReverse: Bool {
            ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
        }
    }

    /// Where React Native looks for Metro when the app sets nothing: `localhost:8081`.
    public static let defaultApplicationDevServer = ApplicationDevServer(host: "localhost", port: 8081)

    /// What one app's preferences say about its dev server.
    public enum ApplicationDevServerSetting: Hashable, Sendable {
        /// `run-as` refused (a release build has no Metro) or adb failed.
        case unreadable
        /// Debuggable, without `debug_http_host`: a React Native app would use `localhost:8081`, but
        /// so is every other debuggable app (the Runner included), so this alone names no dev server.
        case unset
        /// `debug_http_host`, which React Native and Expo's dev launcher both write (live, moto g54:
        /// `127.0.0.1:8081` after opening the dev client).
        case configured(ApplicationDevServer)

        /// The dev server the app uses: the one it names, else React Native's default, which on a
        /// phone is its own `localhost:8081` and on an emulator the Mac through `10.0.2.2` (no rule
        /// needed, so nil). Nil when unreadable.
        public func devServer(physical: Bool) -> ApplicationDevServer? {
            switch self {
            case .unreadable: nil
            case .unset: physical ? AndroidDevServerReverse.defaultApplicationDevServer : nil
            case let .configured(server): server
            }
        }
    }

    /// The dev server a debuggable app names (React Native's "Debug server
    /// host & port for device", `debug_http_host` in the app's default shared preferences). Each
    /// failure is a debug line.
    package static func applicationDevServer(
        applicationID: String,
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting,
        user: AndroidDeviceUser = .owner
    ) async -> ApplicationDevServerSetting {
        guard isPackageName(applicationID) else {
            debugLog("android_dev_server_invalid_package serial=\(serial)")
            return .unreadable
        }
        do {
            // `cat` of a missing file fails like a non-debuggable app does; `|| true` keeps the
            // exit status for `run-as` alone.
            let result = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    // `run-as <package> --user <id> <command>`: its user option follows the package.
                    arguments: [
                        "-s", serial, "shell", "run-as", applicationID,
                    ] + user.arguments + [
                        "sh", "-c",
                        "'cat shared_prefs/\(applicationID)_preferences.xml 2>/dev/null || true'",
                    ],
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            let output = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.termination.succeeded, !output.hasPrefix("run-as:") else {
                let cause = (result.standardOutput + result.standardError)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                debugLog(
                    "android_dev_server_unreadable serial=\(serial) app=\(applicationID) termination=\(result.termination) cause=\(cause.prefix(200))"
                )
                return .unreadable
            }
            return devServer(preferencesXML: result.standardOutput).map { .configured($0) } ?? .unset
        } catch {
            debugLog(
                "android_dev_server_unreadable serial=\(serial) app=\(applicationID) error=\(String(reflecting: type(of: error)))"
            )
            return .unreadable
        }
    }

    /// `<string name="debug_http_host">192.168.0.10:8082</string>` → that host and port. A host
    /// without a port, or a blank value, is React Native's default port on that host.
    static func devServer(preferencesXML xml: String) -> ApplicationDevServer? {
        let key = "name=\"debug_http_host\">"
        guard let start = xml.range(of: key),
              let end = xml[start.upperBound...].range(of: "</string>")
        else { return nil }
        let value = String(xml[start.upperBound ..< end.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        // An unbracketed IPv6 address (`::1`) is a host alone.
        if value.filter({ $0 == ":" }).count > 1, !value.hasPrefix("[") {
            return ApplicationDevServer(host: value, port: defaultApplicationDevServer.port)
        }
        if let colon = value.lastIndex(of: ":"), !value.hasSuffix("]"),
           let port = UInt16(value[value.index(after: colon)...]), port > 0
        {
            return ApplicationDevServer(host: String(value[..<colon]), port: port)
        }
        return ApplicationDevServer(host: value, port: defaultApplicationDevServer.port)
    }

    /// The dev server a dev client was opened on by URL: Expo's
    /// `<scheme>://expo-development-client/?url=http%3A%2F%2F127.0.0.1%3A8081`. Nil for any other URL.
    public static func devServer(openedURL url: URL) -> ApplicationDevServer? {
        guard url.host == "expo-development-client",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = components.queryItems?.first(where: { $0.name == "url" })?.value,
              let server = URLComponents(string: value),
              let host = server.host, !host.isEmpty
        else { return nil }
        let port = server.port ?? (server.scheme == "https" ? 443 : 80)
        guard let port = UInt16(exactly: port), port > 0 else { return nil }
        return ApplicationDevServer(host: host, port: port)
    }

    /// Android package names: letters, digits, `_` and `.`; nothing a shell could read otherwise.
    static func isPackageName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 255 && value.allSatisfy { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == ".")
        }
    }

    /// Reverses the app's dev-server port, only when it is the device's loopback and only when that
    /// port of this Mac answers as Metro (`/status` → `packager-status:running`). The port comes
    /// from the app (its preferences, a URL it was opened with), so without the check a debuggable
    /// app could have Trail open any service listening on the Mac's loopback to every app on the
    /// device. A Metro started later is reversed the next time Trail looks for the inspector.
    package static func reverseIfMetro(
        _ server: ApplicationDevServer,
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting,
        ledger: AndroidDevServerReverseLedger = .shared,
        isMetro: @Sendable (UInt16) async -> Bool = { await answersAsMetro(port: $0) }
    ) async {
        guard server.needsReverse else { return }
        guard await isMetro(server.port) else {
            debugLog("android_adb_reverse_skipped_not_metro serial=\(serial) port=\(server.port)")
            return
        }
        await apply(ports: [server.port], adbPath: adbPath, serial: serial, executor: executor, ledger: ledger)
    }

    /// Whether `127.0.0.1:port` is a Metro dev server, asked over HTTP with no proxy.
    static func answersAsMetro(port: UInt16) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/status") else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = URLSessionTimeout.host(1.5)
        configuration.timeoutIntervalForResource = URLSessionTimeout.host(1.5)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
            return String(decoding: data.prefix(256), as: UTF8.self).contains("packager-status:running")
        } catch {
            debugLog("android_dev_server_status_unanswered port=\(port) error=\(String(reflecting: type(of: error)))")
            return false
        }
    }

    /// Applies one `adb reverse tcp:P tcp:P` per port, in parallel. Never throws.
    ///
    /// `adb reverse --list` comes first: a port the device already reverses (the user's own rule,
    /// or one a Session of this daemon made) is left alone and is not recorded, so the Session's
    /// end never removes a rule Trail did not create. Each rule Trail creates is recorded in
    /// `ledger`, and `release` removes exactly those.
    package static func apply(
        ports: [UInt16],
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting,
        ledger: AndroidDevServerReverseLedger = .shared
    ) async {
        guard !ports.isEmpty else { return }
        let existing = await listedPorts(adbPath: adbPath, serial: serial, executor: executor)
        let missing = ports.filter { port in
            guard let existing else { return true }
            if existing.contains(port) {
                debugLog("android_adb_reverse_preexisting serial=\(serial) port=\(port)")
                return false
            }
            return true
        }
        await withTaskGroup(of: Void.self) { group in
            for port in missing {
                group.addTask {
                    if await reverse(port: port, adbPath: adbPath, serial: serial, executor: executor) {
                        await ledger.record(port: port, serial: serial)
                    }
                }
            }
        }
    }

    /// Removes the rules Trail created on `serial` (the ledger's ports), at the Session's end.
    /// Best effort: a port that could not be removed is a debug line and is dropped from the
    /// ledger either way (the device may be gone; a later Session lists before it creates).
    package static func release(
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting,
        ledger: AndroidDevServerReverseLedger = .shared
    ) async {
        let ports = await ledger.take(serial: serial)
        guard !ports.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for port in ports {
                group.addTask {
                    await remove(port: port, adbPath: adbPath, serial: serial, executor: executor)
                }
            }
        }
    }

    /// The device-side ports `adb reverse --list` shows; nil when the list could not be read.
    /// A line is `<serial> <device socket> <host socket>`, e.g. `host-19 tcp:8081 tcp:8081`.
    static func listedPorts(
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting
    ) async -> Set<UInt16>? {
        do {
            let result = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "reverse", "--list"],
                    outputLimitBytes: 16 * 1_024
                ),
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else {
                debugLog("android_adb_reverse_list_failed serial=\(serial) termination=\(result.termination)")
                return nil
            }
            return parseReverseList(result.standardOutput)
        } catch {
            debugLog(
                "android_adb_reverse_list_failed serial=\(serial) error=\(String(reflecting: type(of: error)))"
            )
            return nil
        }
    }

    static func parseReverseList(_ output: String) -> Set<UInt16> {
        var ports: Set<UInt16> = []
        for line in output.split(whereSeparator: \.isNewline) {
            let tokens = line.split(whereSeparator: \.isWhitespace)
            guard tokens.count >= 2 else { continue }
            let deviceSocket = tokens[tokens.count - 2]
            guard deviceSocket.hasPrefix("tcp:"), let port = UInt16(deviceSocket.dropFirst(4)) else { continue }
            ports.insert(port)
        }
        return ports
    }

    /// Whether the rule was created.
    private static func reverse(
        port: UInt16,
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting
    ) async -> Bool {
        do {
            let result = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"],
                    outputLimitBytes: 4 * 1_024
                ),
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else {
                let cause = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
                debugLog(
                    "android_adb_reverse_failed serial=\(serial) port=\(port) termination=\(result.termination) stderr=\(cause.prefix(200))"
                )
                return false
            }
            return true
        } catch {
            debugLog(
                "android_adb_reverse_failed serial=\(serial) port=\(port) error=\(String(reflecting: type(of: error)))"
            )
            return false
        }
    }

    private static func remove(
        port: UInt16,
        adbPath: String,
        serial: String,
        executor: any AndroidCommandExecuting
    ) async {
        do {
            let result = try await executor.run(
                AndroidCommand(
                    executable: adbPath,
                    arguments: ["-s", serial, "reverse", "--remove", "tcp:\(port)"],
                    outputLimitBytes: 4 * 1_024
                ),
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else {
                let cause = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
                debugLog(
                    "android_adb_reverse_remove_failed serial=\(serial) port=\(port) termination=\(result.termination) stderr=\(cause.prefix(200))"
                )
                return
            }
            debugLog("android_adb_reverse_removed serial=\(serial) port=\(port)")
        } catch {
            debugLog(
                "android_adb_reverse_remove_failed serial=\(serial) port=\(port) error=\(String(reflecting: type(of: error)))"
            )
        }
    }

    private static func debugLog(_ message: String) {
        AndroidLog.devServer.debug("\(message, privacy: .private)")
    }
}

/// The `adb reverse` rules Trail created, per device serial, so the Session's end removes those and
/// only those. Process-wide: the application provider and the React Native Tool provider both
/// create rules for the same device and share one record.
package actor AndroidDevServerReverseLedger {
    package static let shared = AndroidDevServerReverseLedger()

    private var portsBySerial: [String: Set<UInt16>] = [:]

    package init() {}

    func record(port: UInt16, serial: String) {
        portsBySerial[serial, default: []].insert(port)
    }

    /// The ports recorded for `serial`, forgotten at once.
    func take(serial: String) -> Set<UInt16> {
        portsBySerial.removeValue(forKey: serial) ?? []
    }

    package func ports(serial: String) -> Set<UInt16> {
        portsBySerial[serial] ?? []
    }
}
