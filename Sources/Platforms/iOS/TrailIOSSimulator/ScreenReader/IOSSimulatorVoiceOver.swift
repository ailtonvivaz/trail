import Foundation
import TrailIOSShared
import TrailRuntime

/// VoiceOver of one iOS Simulator Session: on/off, commands, cursor and actions through
/// the resident guest helper `trail-sim-screen-reader`; the state read before every input comes from
/// the host, without a guest round-trip. What VoiceOver SAYS (speech, app announcements) is not read from
/// the helper: it comes from the log of the `vot` process (`speechJournal()`, `IOSSimulatorVoiceOverLogReader`),
/// pushed, with the full text, like on the physical iPhone.
///
/// Rules measured on iOS 27.2:
/// - The Session's HID connection must exist before VoiceOver starts, or VoiceOver picks an empty
///   display and drops every touch. The caller prepares input first.
/// - The helper's server connection dies when VoiceOver restarts: after turning it on, the helper
///   process is started again.
/// - VoiceOver takes 1–20 s to answer after turning on and sometimes turns itself back off: the wait
///   is `IOSSimulatorVoiceOverStart`.
public actor IOSSimulatorVoiceOver {
    /// What `cursor` read: the frame is in screen points; fields the server did not report are nil.
    public struct Cursor: Sendable, Equatable {
        public let frame: CGRect?
        public let label: String?
        public let processID: Int32?
        public let bundleID: String?
        public let rotor: String?
    }

    static let recipe = IOSSimulatorGuestHelperRecipe(
        name: "trail-sim-screen-reader",
        source: Bundle.module.url(forResource: "trail-sim-screen-reader", withExtension: "m"),
        // v7: `speechRate`/`setSpeechRate` (v8: by AXSettings; v9: fresh reads). v10: no speech journal, `speech` and
        // `follow` gone (speech comes from VoiceOver's log). v11: `status` says whether the helper is stale.
        // v12: `captionPanel`/`setCaptionPanel`. v13: setting-only read for touch dispatch.
        // v14: restore application accessibility independently of VoiceOver.
        version: "v14",
        frameworks: ["Foundation"],
        entitlements: ["com.apple.accessibility.api"],
        deploymentTarget: "17.0"
    )

    /// How long the device's preference file may lag a toggle Trail made (measured 1–3 s).
    static let preferenceLag: TimeInterval = 6

    /// VoiceOver going down keeps running this long after the setting flips off.
    static let shutdownSettle: Duration = .seconds(3)
    /// How long VoiceOver's server must keep answering to count as started: a start that will not
    /// hold goes off (or loses its server) within that.
    static let holdCheck: Duration = .milliseconds(1_500)

    private let deviceUDID: String
    private let helper: IOSSimulatorResidentGuestHelper
    private let preferences: IOSSimulatorAccessibilityPreferences
    private let restoreFiles: IOSVoiceOverRestoreFiles?
    private let deviceID: DeviceID
    /// The state Trail confirmed last and when; the host preference lags a toggle by 1–3 s.
    private var confirmed: (enabled: Bool, at: Date)?
    private var supportedCommandNames: Set<String>?
    private var lastDisabled: ContinuousClock.Instant?
    /// The Session's VoiceOver speech: the log of VoiceOver's own process, read apart from the helper.
    private let logReader: IOSSimulatorVoiceOverLogReader

    public init(
        deviceID: DeviceID,
        configuration: IOSSimulatorConfiguration,
        commandExecutor: any SimulatorCommandExecuting,
        launcher: any IOSSimulatorResidentProcessLaunching = SubprocessResidentProcessLauncher(),
        preferences: IOSSimulatorAccessibilityPreferences? = nil,
        restoreFiles: IOSVoiceOverRestoreFiles? = nil
    ) {
        self.deviceID = deviceID
        deviceUDID = deviceID.nativeIdentifier
        logReader = IOSSimulatorVoiceOverLogReader(
            deviceUDID: deviceID.nativeIdentifier,
            xcrunPath: configuration.xcrunPath
        )
        helper = IOSSimulatorResidentGuestHelper(
            helper: IOSSimulatorGuestHelper(
                recipe: Self.recipe,
                configuration: configuration,
                commandExecutor: commandExecutor
            ),
            launch: .init(
                deviceUDID: deviceID.nativeIdentifier,
                arguments: [Self.ownerToken(configuration.dataDirectory)]
            ),
            xcrunPath: configuration.xcrunPath,
            launcher: launcher
        )
        self.preferences = preferences ?? IOSSimulatorAccessibilityPreferences(udid: deviceID.nativeIdentifier)
        self.restoreFiles = restoreFiles
    }

    /// The helper's owner: this daemon's data directory, so daemons of other builds never end
    /// each other's helper on the same Simulator.
    static func ownerToken(_ dataDirectory: URL) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in dataDirectory.standardizedFileURL.path.utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    // MARK: - State

    /// Cheap read for every input: Trail's own confirmed state, unless the device's preference
    /// changed after it (someone else toggled VoiceOver), then the preference.
    public func observedEnabled() -> Bool {
        let preference = preferences.voiceOverEnabled()
        // The guest writes the file 1–3 s after a toggle, sometimes with the old value first: only
        // a change well after Trail's own is someone else's.
        if let confirmed,
           preference.modified.map({ $0 <= confirmed.at.addingTimeInterval(Self.preferenceLag) }) ?? true
        {
            return confirmed.enabled
        }
        return preference.enabled ?? false
    }

    /// A read through the helper: the setting itself.
    public func status() async throws -> (enabled: Bool, server: Bool) {
        let current = try await startStatus()
        return (current.enabled, current.server)
    }

    /// Reads only the live setting, so deciding whether to dispatch a touch never waits for the
    /// VoiceOver server to answer.
    func enabledForTouch() async throws -> Bool {
        let answer = try await request(["op": "enabled"])
        guard let enabled = answer["enabled"] as? Bool else {
            throw TrailError(code: .protocolMismatch, message: "The VoiceOver helper did not report whether VoiceOver is on.")
        }
        return enabled
    }

    package func restoreAppAccess() async throws -> Bool {
        try await request(["op": "restoreAppAccess"])["restored"] as? Bool == true
    }

    private func startStatus() async throws -> IOSSimulatorVoiceOverStart.Status {
        let answer = try await request(["op": "status"])
        return .init(
            enabled: answer["enabled"] as? Bool ?? false,
            server: answer["server"] as? Bool ?? false,
            stale: answer["stale"] as? Bool ?? false
        )
    }

    /// VoiceOver's speaking rate as its Settings slider holds it, 0...1 (0.5 is the default). Read
    /// with VoiceOver off too: it is a preference, not the server's.
    public func speechRate() async throws -> Double {
        let answer = try await request(["op": "speechRate"])
        guard let rate = (answer["rate"] as? NSNumber)?.doubleValue else {
            throw TrailError(code: .internal, message: "VoiceOver's speech rate answer had no rate.")
        }
        return rate
    }

    /// Writes VoiceOver's speaking rate (0...1) and returns it read back.
    public func setSpeechRate(_ rate: Double) async throws -> Double {
        let answer = try await request(["op": "setSpeechRate", "rate": rate])
        guard let confirmed = (answer["rate"] as? NSNumber)?.doubleValue else {
            throw TrailError(code: .internal, message: "VoiceOver's speech rate answer had no rate.")
        }
        return confirmed
    }

    /// Whether VoiceOver's Caption Panel shows what it says on the screen. Read with VoiceOver off
    /// too: it is a preference, not the server's.
    public func captionPanel() async throws -> Bool {
        let answer = try await request(["op": "captionPanel"])
        guard let shown = (answer["shown"] as? NSNumber)?.boolValue else {
            throw TrailError(code: .internal, message: "VoiceOver's caption panel answer had no value.")
        }
        return shown
    }

    /// Shows or hides VoiceOver's Caption Panel and returns it read back.
    public func setCaptionPanel(_ shown: Bool) async throws -> Bool {
        let answer = try await request(["op": "setCaptionPanel", "shown": shown])
        guard let confirmed = (answer["shown"] as? NSNumber)?.boolValue else {
            throw TrailError(code: .internal, message: "VoiceOver's caption panel answer had no value.")
        }
        return confirmed
    }

    /// Turns VoiceOver on or off and returns the state read back. On: records the restore first,
    /// then waits for the server to answer, trying again when it does not.
    public func setEnabled(_ enabled: Bool) async throws -> Bool {
        let before = try await status()
        if before.enabled == enabled, !enabled || before.server {
            confirmed = (enabled, Date())
            return enabled
        }
        if enabled {
            // Before the change: a daemon that dies with VoiceOver on puts it back on the next
            // acquisition. VoiceOver on before Trail stays Trail's to leave alone.
            if !before.enabled { try restoreFiles?.save(.init(), for: deviceID) }
            // VoiceOver turned on while the previous one is still going down turns itself off ~3 s
            // later (measured 27.2): wait for that shutdown first.
            if let lastDisabled {
                let settled = lastDisabled + Self.shutdownSettle
                if ContinuousClock.now < settled { try await Task.sleep(until: settled) }
            }
            guard try await start() else {
                // Never leave a half-started VoiceOver behind a reported "off"; one that was on before
                // Trail stays the user's.
                if !before.enabled {
                    _ = try await request(["op": "disable"])
                    lastDisabled = .now
                    try restoreFiles?.remove(deviceID)
                }
                confirmed = (false, Date())
                return false
            }
        } else {
            _ = try await request(["op": "disable"])
            lastDisabled = .now
            try restoreFiles?.remove(deviceID)
        }
        let after = try await status()
        confirmed = (after.enabled, Date())
        supportedCommandNames = nil
        return after.enabled
    }

    /// Off and on again without touching the restore record: the touch connection changed and
    /// VoiceOver keeps listening to the old one.
    public func restartForNewTouchConnection() async throws {
        _ = try await request(["op": "disable"])
        try await Task.sleep(for: Self.shutdownSettle)
        let answered = try await start()
        confirmed = (try await status().enabled, Date())
        supportedCommandNames = nil
        if !answered {
            IOSSimulatorLog.runtime.debug(
                "VoiceOver did not answer after restarting for touch device=\(self.deviceUDID, privacy: .id)"
            )
        }
    }

    /// Turns VoiceOver on and waits for a server that holds (`IOSSimulatorVoiceOverStart`).
    private func start() async throws -> Bool {
        let started = ContinuousClock.now
        let outcome = try await IOSSimulatorVoiceOverStart(hold: Self.holdCheck, settle: Self.shutdownSettle).run(.init(
            enable: { _ = try await self.request(["op": "enable"]) },
            restartHelper: { await self.helper.restart() },
            status: { try await self.startStatus() },
            sleep: { try await Task.sleep(for: $0) },
            now: { ContinuousClock.now }
        ))
        IOSSimulatorLog.runtime.debug(
            "VoiceOver start device=\(self.deviceUDID, privacy: .id) started=\(outcome.started, privacy: .public) ms=\(Int((ContinuousClock.now - started) / .milliseconds(1)), privacy: .public) reads=\(outcome.reads, privacy: .public) reenabled=\(outcome.reenabled, privacy: .public) helperRestarts=\(outcome.helperRestarts, privacy: .public) enabled=\(outcome.last?.enabled ?? false, privacy: .public) server=\(outcome.last?.server ?? false, privacy: .public)"
        )
        return outcome.started
    }

    // MARK: - Commands and cursor

    /// The VOSCommand names this runtime has, among `names`; read once per VoiceOver start.
    public func supportedCommands(among names: [String]) async throws -> Set<String> {
        if let supportedCommandNames { return supportedCommandNames }
        let answer = try await request(["op": "commands", "names": names])
        let supported = Set(answer["supported"] as? [String] ?? [])
        if !supported.isEmpty { supportedCommandNames = supported }
        return supported
    }

    /// Sends a VoiceOver command by its VOSCommand name; returns whether VoiceOver handled it.
    public func command(_ name: String) async throws -> Bool {
        let answer = try await request(["op": "command", "name": name])
        return answer["handled"] as? Bool ?? false
    }

    public func cursor() async throws -> Cursor {
        let answer = try await request(["op": "cursor"])
        var frame: CGRect?
        if let object = answer["frame"] as? [String: Any],
           let x = object["x"] as? Double, let y = object["y"] as? Double,
           let width = object["width"] as? Double, let height = object["height"] as? Double
        {
            frame = CGRect(x: x, y: y, width: width, height: height)
        }
        return Cursor(
            frame: frame,
            label: answer["label"] as? String,
            processID: (answer["pid"] as? Int).map { Int32($0) },
            bundleID: answer["bundleID"] as? String,
            rotor: answer["rotor"] as? String
        )
    }

    /// `press` or `longPress` on the cursor's element. A press that navigates returns once the app
    /// handled it (measured up to ~3 s).
    public func perform(_ action: CursorAction) async throws {
        let answer = try await request(["op": action.rawValue], timeout: .seconds(15))
        guard answer["performed"] as? Bool ?? false else {
            throw TrailError(
                code: .targetNotActionable,
                message: "The element under the VoiceOver cursor did not take the action.",
                details: [.init(key: "action", value: action.rawValue)]
            )
        }
    }

    /// The journal of what VoiceOver says (phrases, app announcements, cursor line), fed by the log of its `vot`
    /// process (`simctl spawn … log stream`), the same lines and the same journal as the physical iPhone. Opens the
    /// log stream on first use (call it only with VoiceOver on) and again when its process exited. Throws a
    /// `TrailError` when the stream cannot be opened. Cursor and rotor still come from the helper (`cursor()`).
    public func speechJournal() async throws -> VoiceOverLogJournal {
        try await logReader.start()
        return logReader.journal
    }

    public enum CursorAction: String, Sendable {
        case press
        case longPress
    }

    /// Ends the helper and the log stream; the Session is going away.
    public func close() async {
        await helper.close()
        await logReader.close()
    }

    // MARK: - Wire

    private func request(_ body: [String: Any], timeout: Duration? = nil) async throws -> [String: Any] {
        do {
            return try await requestOnce(body, timeout: timeout)
        } catch let error as TrailError where error.details.contains(where: { $0.key == "cause" && $0.value.hasPrefix("stale") }) {
            // VoiceOver restarted behind this helper (elsewhere, or Trail's own off): a fresh one.
            IOSSimulatorLog.runtime.debug(
                "VoiceOver helper connection is stale; restarting it device=\(self.deviceUDID, privacy: .id) op=\(body["op"] as? String ?? "", privacy: .private)"
            )
            await helper.restart()
            return try await requestOnce(body, timeout: timeout)
        }
    }

    private func requestOnce(_ body: [String: Any], timeout: Duration? = nil) async throws -> [String: Any] {
        let line = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        let text = try await helper.request(line, timeout: timeout)
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The VoiceOver helper answered something that is not JSON.",
                details: [.init(key: "answer", value: String(text.prefix(256)))]
            )
        }
        guard object["ok"] as? Bool == true else {
            let error = object["error"] as? String ?? "unknown"
            throw TrailError(
                code: Self.isUnavailable(error) ? .capabilityUnavailable : .hostTransportUnavailable,
                message: "The VoiceOver helper refused the request.",
                retryable: !Self.isUnavailable(error),
                details: [
                    .init(key: "op", value: body["op"] as? String ?? ""),
                    .init(key: "cause", value: String(error.prefix(256))),
                ]
            )
        }
        return object
    }

    private static func isUnavailable(_ error: String) -> Bool {
        error.contains("is not available") || error.contains("unknown command") || error.contains("cannot perform")
            || error.contains("on no element")
    }
}

/// The device's accessibility preferences, read on the host from the Simulator's data directory.
public struct IOSSimulatorAccessibilityPreferences: Sendable {
    public let file: URL

    public init(udid: String, devicesDirectory: URL? = nil) {
        let devices = devicesDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
        file = devices
            .appendingPathComponent(udid, isDirectory: true)
            .appendingPathComponent("data/Library/Preferences/com.apple.Accessibility.plist")
    }

    /// `VoiceOverTouchEnabled` and when the file last changed; nil when unreadable (no file yet is off).
    public func voiceOverEnabled() -> (enabled: Bool?, modified: Date?) {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let data = try Data(contentsOf: file)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            let value = plist?["VoiceOverTouchEnabled"]
            let enabled = (value as? Bool) ?? (value as? Int).map { $0 != 0 } ?? false
            return (enabled, attributes[.modificationDate] as? Date)
        } catch CocoaError.fileReadNoSuchFile {
            return (false, nil)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Accessibility preferences unreadable path=\(self.file.path, privacy: .private) cause=\(error: error)"
            )
            return (nil, nil)
        }
    }
}

// MARK: - Restore

/// Trail turned VoiceOver on for this device; `owner` is the daemon process that did it.
public struct IOSVoiceOverRestoreRecord: Codable, Sendable, Hashable {
    public let owner: String

    public init(owner: String = ScreenReaderRestoreOwner.process) {
        self.owner = owner
    }
}

/// One JSON file per device under `<data home>/screen-reader/`, next to Android's TalkBack records.
public struct IOSVoiceOverRestoreFiles: Sendable {
    public let directory: URL

    public init(dataDirectory: URL) {
        directory = dataDirectory.appendingPathComponent("screen-reader", isDirectory: true)
    }

    public func load(_ deviceID: DeviceID) throws -> IOSVoiceOverRestoreRecord? {
        let url = file(for: deviceID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(IOSVoiceOverRestoreRecord.self, from: Data(contentsOf: url))
    }

    public func save(_ record: IOSVoiceOverRestoreRecord, for deviceID: DeviceID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: file(for: deviceID), options: .atomic)
    }

    public func remove(_ deviceID: DeviceID) throws {
        let url = file(for: deviceID)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func file(for deviceID: DeviceID) -> URL {
        let safe = deviceID.rawValue.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        return directory.appendingPathComponent("voiceover-\(String(safe)).json")
    }
}

/// When a Session puts VoiceOver back off.
public enum IOSVoiceOverRestoreMoment: Sendable {
    /// A new Session: only a record a dead daemon left.
    case acquisition
    /// The daemon stops: only this process's record.
    case runtimeShutdown

    func applies(to record: IOSVoiceOverRestoreRecord) -> Bool {
        switch self {
        case .acquisition: record.owner != ScreenReaderRestoreOwner.process
        case .runtimeShutdown: record.owner == ScreenReaderRestoreOwner.process
        }
    }
}

extension IOSSimulatorVoiceOver {
    /// Turns VoiceOver off when a record says Trail turned it on and `moment` covers it. Best
    /// effort: a failure is logged and the record stays for the next chance.
    @discardableResult
    public func restore(_ moment: IOSVoiceOverRestoreMoment) async -> Bool {
        guard let restoreFiles else { return false }
        do {
            guard let record = try restoreFiles.load(deviceID), moment.applies(to: record) else { return false }
            if try await status().enabled {
                _ = try await request(["op": "disable"])
                lastDisabled = .now
            }
            try restoreFiles.remove(deviceID)
            confirmed = (false, Date())
            IOSSimulatorLog.runtime.debug(
                "VoiceOver restored off device=\(self.deviceUDID, privacy: .id) moment=\(String(describing: moment), privacy: .private)"
            )
            return true
        } catch {
            IOSSimulatorLog.runtime.debug(
                "VoiceOver restore failed device=\(self.deviceUDID, privacy: .id) moment=\(String(describing: moment), privacy: .private) cause=\(error: error)"
            )
            return false
        }
    }
}

/// Turning off VoiceOver can also turn off application accessibility for subsequently launched
/// apps. A stale root is the signal to check that setting. Only retry a read, never the input.
package enum IOSSimulatorAccessibilityRead {
    package static func recoveringStaleRoot<Value: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        read: () async throws -> Value,
        restore: () async throws -> Bool
    ) async throws -> Value {
        do {
            return try await read()
        } catch let stale as TrailError where stale.code == .capabilityUnavailable
            && stale.details.contains(.init(key: "diagnostic", value: "ios_accessibility_root_stale"))
        {
            try Task.checkCancellation()
            let restored: Bool
            do {
                restored = try await restore()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                IOSSimulatorLog.runtime.debug("Application accessibility could not be restored error=\(error: error)")
                throw stale
            }
            guard restored else { throw stale }
            try Task.checkCancellation()
            return try await read()
        }
    }
}
