import Foundation
import ObjectiveC
import Synchronization
import TrailLogging
import TrailRuntime

/// Draws and clears the time on a booted Simulator's status bar.
public protocol IOSSimulatorStatusBarOverriding: Sendable {
    /// Replaces the status bar's time with `text`, an ISO 8601 time with milliseconds
    /// (`IOSSimulatorStatusBarClock.text(for:timeZone:hostTimeZone:)`).
    func overrideTime(_ text: String, udid: String) async throws
    /// Puts the device's own time back on the status bar, leaving any other override in place.
    func clearTime(udid: String) async throws
}

/// The custom time Trail draws on a Simulator's status bar, kept across Sessions and reboots.
///
/// The bar does not keep time by itself, so the record holds the moment the time was set: the
/// time shown is `customTime` plus what has passed on the Mac since `setAt`.
public struct IOSSimulatorStatusBarTimeRecord: Codable, Hashable, Sendable {
    public let customTime: Date
    public let setAt: Date
    /// IANA zone the time is shown in: the device's.
    public let timeZone: String

    public init(customTime: Date, setAt: Date, timeZone: String) {
        self.customTime = customTime
        self.setAt = setAt
        self.timeZone = timeZone
    }

    /// The time the bar should show at `now`.
    public func shownTime(at now: Date) -> Date {
        customTime.addingTimeInterval(now.timeIntervalSince(setAt))
    }
}

/// The custom status bar time of each Simulator: draws it in
/// process through CoreSimulator, draws it again on every minute while a Session is open on the
/// device, and puts it back when a Session opens or SpringBoard restarted.
///
/// One instance per daemon, shared by the adapter (Session open and close) and the tools
/// provider (get and set).
public actor IOSSimulatorStatusBarClock {
    private static let logger = TrailLogger(.ios, "regional.status-bar")

    private let files: IOSSimulatorRegionalRecordFiles<IOSSimulatorStatusBarTimeRecord>
    private let overriding: any IOSSimulatorStatusBarOverriding
    private let now: @Sendable () -> Date
    /// The Mac's zone: CoreSimulator writes an ISO time in it.
    private let hostTimeZone: TimeZone
    /// The minute loop of each device, owned by the Session generation that started it.
    private var tickers: [DeviceID: (generation: UInt64, task: Task<Void, Never>)] = [:]

    public init(
        dataDirectory: URL,
        overriding: any IOSSimulatorStatusBarOverriding = IOSSimulatorCoreSimulatorStatusBar(),
        now: @escaping @Sendable () -> Date = Date.init,
        hostTimeZone: TimeZone = .current
    ) {
        files = IOSSimulatorRegionalRecordFiles(dataDirectory: dataDirectory, prefix: "status-bar-time")
        self.overriding = overriding
        self.now = now
        self.hostTimeZone = hostTimeZone
    }

    /// The time the bar shows now, nil when it shows the device's own.
    public func shownTime(deviceID: DeviceID) -> Date? {
        record(deviceID)?.shownTime(at: now())
    }

    /// Draws `customTime` on the bar from now on, in the device's `timeZone`, and keeps
    /// it moving while the Session `generation` is open.
    public func set(
        _ customTime: Date,
        timeZone: String,
        deviceID: DeviceID,
        generation: UInt64
    ) async throws {
        let record = IOSSimulatorStatusBarTimeRecord(
            customTime: customTime,
            setAt: now(),
            timeZone: timeZone
        )
        try await draw(record, deviceID: deviceID)
        try files.save(record, for: deviceID)
        // A new time moves the minute boundary the running loop sleeps toward.
        startTicking(deviceID, generation: generation, restart: true)
    }

    /// Writes the time again in the device's new zone, keeping the time itself. Nothing when the
    /// bar shows the device's own time.
    public func reformat(timeZone: String, deviceID: DeviceID) async throws {
        guard let current = record(deviceID) else { return }
        let record = IOSSimulatorStatusBarTimeRecord(
            customTime: current.customTime,
            setAt: current.setAt,
            timeZone: timeZone
        )
        try await draw(record, deviceID: deviceID)
        try files.save(record, for: deviceID)
        // The zone can move the boundary (half-hour zones): the loop sleeps to the new one.
        if let running = tickers[deviceID] {
            startTicking(deviceID, generation: running.generation, restart: true)
        }
    }

    /// Puts the device's own time back on the bar and forgets the custom one.
    public func clear(deviceID: DeviceID) async throws {
        stopTicking(deviceID)
        try await overriding.clearTime(udid: deviceID.nativeIdentifier)
        try files.remove(deviceID)
    }

    /// A Session opened on the device: draws the recorded time (a reboot drops it) and keeps it
    /// moving. Best effort: a failure is logged and `regional get` still reports the record.
    public func resume(deviceID: DeviceID, generation: UInt64) async {
        guard let record = record(deviceID) else { return }
        do {
            try await draw(record, deviceID: deviceID)
            startTicking(deviceID, generation: generation)
        } catch {
            Self.logger.notice(
                "Could not put the status bar time back device=\(deviceID.rawValue, privacy: .id) cause=\(error: error)"
            )
        }
    }

    /// The device's Session `generation` closed: the bar keeps the last time drawn and stops
    /// moving. A newer Session's loop is left alone.
    public func suspend(deviceID: DeviceID, generation: UInt64) {
        guard tickers[deviceID]?.generation == generation else { return }
        stopTicking(deviceID)
    }

    /// Whether the minute loop runs for the device (tests).
    func isTicking(deviceID: DeviceID) -> Bool {
        tickers[deviceID] != nil
    }

    /// Draws the time for the minute the bar is in now. One tick of the minute loop.
    func tick(deviceID: DeviceID) async throws {
        guard let record = record(deviceID) else {
            stopTicking(deviceID)
            return
        }
        try await draw(record, deviceID: deviceID)
    }

    /// What CoreSimulator takes to draw `date` as "HH:mm" in the device's `timeZone`.
    ///
    /// Its text form refuses minute 00 ("12:00", "9:00": EINVAL) and pads a one-digit hour, so
    /// Trail always sends an ISO time with milliseconds, which CoreSimulator draws as "HH:mm" in
    /// the Mac's zone: the device's wall-clock hour and minute, placed in the Mac's zone. The
    /// language's 12-hour form cannot be drawn (measured on iOS 27.2).
    public static func text(for date: Date, timeZone: String, hostTimeZone: TimeZone) -> String {
        var device = Calendar(identifier: .gregorian)
        device.timeZone = TimeZone(identifier: timeZone) ?? hostTimeZone
        var host = Calendar(identifier: .gregorian)
        host.timeZone = hostTimeZone
        var wallClock = device.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        wallClock.second = 0
        // A wall-clock time the Mac's zone skips (spring forward) lands an hour later: Calendar
        // resolves it forward, and the bar shows one odd minute at most twice a year.
        let placed = host.date(from: wallClock) ?? date
        return placed.formatted(
            Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
        )
    }

    /// Seconds from `shown` to the next minute boundary of the time shown.
    static func secondsToNextMinute(after shown: Date) -> TimeInterval {
        let seconds = shown.timeIntervalSinceReferenceDate
        let next = (seconds / 60).rounded(.down) * 60 + 60
        return max(next - seconds, 0.05)
    }

    // MARK: - Private

    private func record(_ deviceID: DeviceID) -> IOSSimulatorStatusBarTimeRecord? {
        do {
            return try files.load(deviceID)
        } catch {
            Self.logger.notice(
                "Unreadable status bar time record device=\(deviceID.rawValue, privacy: .id) cause=\(error: error)"
            )
            return nil
        }
    }

    private func draw(_ record: IOSSimulatorStatusBarTimeRecord, deviceID: DeviceID) async throws {
        let text = Self.text(for: record.shownTime(at: now()), timeZone: record.timeZone, hostTimeZone: hostTimeZone)
        try await overriding.overrideTime(text, udid: deviceID.nativeIdentifier)
    }

    /// Starts the minute loop for `generation`. A loop already running for the same generation is
    /// kept, unless `restart` (the time it sleeps toward is stale).
    private func startTicking(_ deviceID: DeviceID, generation: UInt64, restart: Bool = false) {
        if let current = tickers[deviceID] {
            guard current.generation != generation || restart else { return }
            current.task.cancel()
        }
        let task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let shown = await self.shownTime(deviceID: deviceID) else { return }
                do {
                    try await Task.sleep(for: .seconds(Self.secondsToNextMinute(after: shown)))
                    try await self.tick(deviceID: deviceID)
                } catch is CancellationError {
                    return
                } catch {
                    // The device stopped or CoreSimulator went away: the next Session resumes it.
                    Self.logger.debug(
                        "Status bar time tick failed; stopping device=\(deviceID.rawValue, privacy: .id) cause=\(error: error)"
                    )
                    await self.suspend(deviceID: deviceID, generation: generation)
                    return
                }
            }
        }
        tickers[deviceID] = (generation, task)
    }

    private func stopTicking(_ deviceID: DeviceID) {
        tickers.removeValue(forKey: deviceID)?.task.cancel()
    }
}

/// The status bar through the host's CoreSimulator, in process (milliseconds; `simctl
/// status_bar` pays a process launch per minute instead).
///
/// Measured on iOS 27.2: the time takes text, shown as is (but minute 00 is refused),
/// or an ISO 8601 date with fractional seconds, which CoreSimulator writes in the Mac's zone and
/// 24 hours; any other ISO form is refused. Trail always sends the ISO form.
/// `clearStatusBarOverrides:` honours only its "everything" bit, so clearing the time alone
/// reads the other overrides first and draws them again.
public final class IOSSimulatorCoreSimulatorStatusBar: IOSSimulatorStatusBarOverriding {
    /// The only bit of `clearStatusBarOverrides:error:`'s mask the guest acts on: all overrides.
    static let clearEverythingMask: UInt64 = 1 << 31

    private let frameworks = Mutex<IOSSimulatorPrivateFrameworks?>(nil)

    public init() {}

    public func overrideTime(_ text: String, udid: String) async throws {
        let device = try device(udid: udid)
        let text = text as NSString
        try Self.call(device, "overrideStatusBarTimeString:error:") { implementation, selector, error in
            typealias Fn = @convention(c) (
                AnyObject, Selector, NSString, AutoreleasingUnsafeMutablePointer<NSError?>
            ) -> Bool
            return unsafeBitCast(implementation, to: Fn.self)(device, selector, text, error)
        }
    }

    public func clearTime(udid: String) async throws {
        let device = try device(udid: udid)
        let others = try Self.currentOverrides(device)
        try Self.call(device, "clearStatusBarOverrides:error:") { implementation, selector, error in
            typealias Fn = @convention(c) (
                AnyObject, Selector, UInt64, AutoreleasingUnsafeMutablePointer<NSError?>
            ) -> Bool
            return unsafeBitCast(implementation, to: Fn.self)(device, selector, Self.clearEverythingMask, error)
        }
        try Self.restore(others, on: device)
    }

    // MARK: - Other overrides

    /// The overrides other than the time, as CoreSimulator reports them (nil = not overridden).
    struct OtherOverrides {
        var dataNetworkType: NSNumber?
        var wiFiMode: NSNumber?
        var wiFiBars: NSNumber?
        var cellularMode: NSNumber?
        var operatorName: NSString?
        var cellularBars: NSNumber?
        var batteryState: NSNumber?
        var batteryLevel: NSNumber?
        var showNotCharging: NSNumber?
    }

    private static func currentOverrides(_ device: NSObject) throws -> OtherOverrides {
        var time: AnyObject?, data: AnyObject?, wiFiMode: AnyObject?, wiFiBars: AnyObject?
        var cellMode: AnyObject?, operatorName: AnyObject?, cellBars: AnyObject?
        var batteryState: AnyObject?, batteryLevel: AnyObject?, notCharging: AnyObject?
        try call(
            device,
            "currentStatusBarOverridesForTimeString:dataNetworkType:wiFiMode:wiFiBars:cellularMode:operatorName:cellularBars:batteryState:batteryLevel:showNotCharging:error:"
        ) { implementation, selector, error in
            typealias Out = AutoreleasingUnsafeMutablePointer<AnyObject?>
            typealias Fn = @convention(c) (
                AnyObject, Selector, Out, Out, Out, Out, Out, Out, Out, Out, Out, Out,
                AutoreleasingUnsafeMutablePointer<NSError?>
            ) -> Bool
            return unsafeBitCast(implementation, to: Fn.self)(
                device, selector, &time, &data, &wiFiMode, &wiFiBars, &cellMode, &operatorName,
                &cellBars, &batteryState, &batteryLevel, &notCharging, error
            )
        }
        return OtherOverrides(
            dataNetworkType: data as? NSNumber,
            wiFiMode: wiFiMode as? NSNumber,
            wiFiBars: wiFiBars as? NSNumber,
            cellularMode: cellMode as? NSNumber,
            operatorName: operatorName as? NSString,
            cellularBars: cellBars as? NSNumber,
            batteryState: batteryState as? NSNumber,
            batteryLevel: batteryLevel as? NSNumber,
            showNotCharging: notCharging as? NSNumber
        )
    }

    /// Draws `others` again after a clear of everything. A group CoreSimulator reported only in
    /// part is left cleared and logged: its setter takes the whole group.
    private static func restore(_ others: OtherOverrides, on device: NSObject) throws {
        typealias ErrorOut = AutoreleasingUnsafeMutablePointer<NSError?>
        if let type = others.dataNetworkType {
            try call(device, "overrideStatusBarDataNetworkType:error:") { implementation, selector, error in
                typealias Fn = @convention(c) (AnyObject, Selector, UInt64, ErrorOut) -> Bool
                return unsafeBitCast(implementation, to: Fn.self)(device, selector, type.uint64Value, error)
            }
        }
        if let mode = others.wiFiMode, let bars = others.wiFiBars {
            try call(device, "overrideStatusBarWiFiMode:bars:error:") { implementation, selector, error in
                typealias Fn = @convention(c) (AnyObject, Selector, UInt64, UInt64, ErrorOut) -> Bool
                return unsafeBitCast(implementation, to: Fn.self)(
                    device, selector, mode.uint64Value, bars.uint64Value, error
                )
            }
        } else if others.wiFiMode != nil || others.wiFiBars != nil {
            logPartial("wifi")
        }
        if let mode = others.cellularMode, let name = others.operatorName, let bars = others.cellularBars {
            try call(device, "overrideStatusBarCellularMode:operatorName:bars:error:") { implementation, selector, error in
                typealias Fn = @convention(c) (AnyObject, Selector, UInt64, NSString, UInt64, ErrorOut) -> Bool
                return unsafeBitCast(implementation, to: Fn.self)(
                    device, selector, mode.uint64Value, name, bars.uint64Value, error
                )
            }
        } else if others.cellularMode != nil || others.operatorName != nil || others.cellularBars != nil {
            logPartial("cellular")
        }
        if let state = others.batteryState, let level = others.batteryLevel, let notCharging = others.showNotCharging {
            try call(device, "overrideStatusBarBatteryState:batteryLevel:showNotCharging:error:") {
                implementation, selector, error in
                typealias Fn = @convention(c) (AnyObject, Selector, UInt64, UInt64, Bool, ErrorOut) -> Bool
                return unsafeBitCast(implementation, to: Fn.self)(
                    device, selector, state.uint64Value, level.uint64Value, notCharging.boolValue, error
                )
            }
        } else if others.batteryState != nil || others.batteryLevel != nil || others.showNotCharging != nil {
            logPartial("battery")
        }
    }

    private static let logger = TrailLogger(.ios, "regional.status-bar")

    private static func logPartial(_ group: String) {
        logger.notice("Status bar override reported in part; left cleared group=\(group, privacy: .private)")
    }

    // MARK: - CoreSimulator

    private func device(udid: String) throws -> NSObject {
        let loaded: IOSSimulatorPrivateFrameworks
        if let cached = frameworks.withLock({ $0 }) {
            loaded = cached
        } else {
            do {
                loaded = try IOSSimulatorPrivateFrameworks.loadActive(includingSimulatorKit: false)
            } catch {
                throw error.trailError(code: .capabilityUnavailable)
            }
            frameworks.withLock { $0 = loaded }
        }
        return try IOSSimulatorCoreSimulatorDevice.resolve(
            udid: udid,
            toolchain: loaded.toolchain,
            requireBooted: true,
            unavailableCode: .capabilityUnavailable
        )
    }

    private static func call(
        _ device: NSObject,
        _ name: String,
        _ invoke: (IMP, Selector, AutoreleasingUnsafeMutablePointer<NSError?>) -> Bool
    ) throws {
        let selector = NSSelectorFromString(name)
        guard device.responds(to: selector),
              let implementation = class_getMethodImplementation(Swift.type(of: device), selector)
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "CoreSimulator does not expose the status bar override.",
                details: [.init(key: "selector", value: name)]
            )
        }
        var error: NSError?
        guard invoke(implementation, selector, &error) else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator did not take the status bar change.",
                retryable: true,
                details: [.init(key: "cause", value: error.map { "\($0.domain):\($0.code)" } ?? "unknown")]
            )
        }
    }
}
