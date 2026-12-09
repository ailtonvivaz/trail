import Foundation
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// Maps what the device's `os_trace_relay` delivers to Trail's neutral log model (T1-b).
enum IOSDeviceLogRecordMapper {
    /// The text the device redacts dynamic values to when the app is not signed for development.
    static let privateMarker = "<private>"

    static func entry(from record: IOSDeviceLogEntry) -> LogEntry {
        let sourceTimestamp = Date(timeIntervalSince1970: Double(record.timestampMicros) / 1_000_000)
            .formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        let process = record.process.isEmpty ? nil : record.process
        let subsystem = record.subsystem.flatMap { $0.isEmpty ? nil : $0 }
        let category = record.category.flatMap { $0.isEmpty ? nil : $0 }
        return LogEntry(
            raw: raw(of: record),
            severity: severity(level: record.level),
            sourceTimestamp: sourceTimestamp,
            sourceLevel: record.level,
            message: record.message,
            tag: subsystem ?? category ?? process,
            process: process,
            subsystem: subsystem,
            category: category,
            processID: Int(record.pid),
            threadID: Int(clamping: record.threadId)
        )
    }

    static func severity(level: String) -> LogSeverity {
        switch level {
        case "fault": .critical
        case "error": .error
        case "notice": .notice
        case "info": .info
        case "debug": .debug
        default: .unknown
        }
    }

    /// Whether the device redacted a dynamic value of this entry.
    static func isRedacted(_ entry: LogEntry) -> Bool {
        entry.message.contains(privateMarker)
    }

    /// The entry as one JSON line: the device sends binary packets, so the "raw" record is what the relay decoded,
    /// with stable key order.
    private static func raw(of record: IOSDeviceLogEntry) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(record), let text = String(data: data, encoding: .utf8) else {
            // An encodable value of plain fields cannot fail; if it ever does, the message is still the entry.
            IOSDeviceToolsLog.logs.debug("a device log entry could not be re-encoded as its raw line")
            return record.message
        }
        return text
    }
}

/// Which process of the device is an app's main process, from `listapps` and `listprocesses`.
enum IOSDeviceApplicationProcessResolver {
    /// The pid of `bundleIdentifier`'s main process: the process whose executable sits directly in the app's
    /// `.app` directory (an extension's lives deeper, under `PlugIns/`). The lowest pid wins when several match.
    /// `nil` when the app is not installed or not running; `isInstalled` tells which.
    static func resolve(
        bundleIdentifier: String,
        apps: [IOSDeviceInstalledApp],
        processes: [IOSDeviceProcess]
    ) -> (pid: UInt32?, isInstalled: Bool) {
        let resolved = resolveApplication(bundleIdentifier: bundleIdentifier, apps: apps, processes: processes)
        return (resolved.pid, resolved.app != nil)
    }

    /// Resolves `bundleIdentifier` to its installed app descriptor and current main-process pid, if any.
    static func resolveApplication(
        bundleIdentifier: String,
        apps: [IOSDeviceInstalledApp],
        processes: [IOSDeviceProcess]
    ) -> (app: IOSDeviceInstalledApp?, pid: UInt32?) {
        guard let app = apps.first(where: { $0.bundleIdentifier == bundleIdentifier }) else {
            return (nil, nil)
        }
        let main = processes
            .filter { isMainExecutable($0.executable, inBundleAt: app.path) }
            .map(\.pid)
            .min()
        return (app, main)
    }

    /// Whether `executablePath` is the main binary inside `bundlePath` (directly under `.app/`, not `PlugIns/`).
    static func isMainExecutable(_ executablePath: String?, inBundleAt bundlePath: String) -> Bool {
        guard let executablePath else { return false }
        let root = normalized(bundlePath)
        guard !root.isEmpty else { return false }
        let path = normalized(executablePath)
        guard path.hasPrefix(root + "/") else { return false }
        return !path.dropFirst(root.count + 1).contains("/")
    }

    /// A path without scheme, percent-encoding, trailing slash or the `/private` firmlink prefix, so
    /// `file:///private/var/…/App.app/` and `/var/…/App.app` compare equal.
    static func normalized(_ path: String) -> String {
        var text = path
        if text.hasPrefix("file://") { text.removeFirst("file://".count) }
        text = text.removingPercentEncoding ?? text
        while text.count > 1, text.hasSuffix("/") { text.removeLast() }
        if text.hasPrefix("/private/") { text.removeFirst("/private".count) }
        return text
    }
}
