import Foundation
import TrailRuntime

/// Apple's widgets on a Simulator's home screen, and the person's choice to clear them.
///
/// On a warm iOS 27.2 Simulator the default layout's Apple widgets keep six extension processes,
/// about 400 MB, running; without them one is left. Clearing them edits the
/// person's own layout, so it is never automatic: Trail offers, the person accepts, and the change
/// lands at the next boot Trail does. SpringBoard rewrites these files from memory when it stops,
/// so they can only be edited with the device down. A copy of the layout is kept for `restore`.
///
/// Only Apple's widgets go: apps, folders, the dock and other apps' widgets are left as they are,
/// and a stack loses only its Apple elements.
struct SimulatorHomeLayoutStore: Sendable {
    static let layoutFiles = ["IconState.plist", "DesiredIconState.plist"]

    private let directory: URL
    private let deviceDataDirectory: @Sendable (String) -> URL

    init(
        dataDirectory: URL,
        deviceDataDirectory: @escaping @Sendable (String) -> URL = PosterGalleryReaper.coreSimulatorDataDirectory
    ) {
        directory = dataDirectory.appendingPathComponent("simulator-home-layout", isDirectory: true)
        self.deviceDataDirectory = deviceDataDirectory
    }

    private var fileManager: FileManager { .default }

    // MARK: - Reading

    func status(udid: String) -> SimulatorHomeLayoutStatus {
        SimulatorHomeLayoutStatus(
            appleWidgets: appleWidgetCount(udid: udid),
            pending: pending(udid: udid),
            canRestore: fileManager.fileExists(atPath: backupDirectory(udid: udid).path)
        )
    }

    /// `nil` before the device's first boot has written a layout.
    func appleWidgetCount(udid: String) -> Int? {
        let url = springBoardDirectory(udid: udid).appendingPathComponent("IconState.plist")
        guard let layout = Self.readLayout(url) else { return nil }
        return Self.appleWidgetCount(in: layout)
    }

    func pending(udid: String) -> SimulatorHomeLayoutChange? {
        guard let text = try? String(contentsOf: pendingURL(udid: udid), encoding: .utf8) else { return nil }
        return SimulatorHomeLayoutChange(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - The person's choice

    /// Records the change for the next boot Trail does.
    @discardableResult
    func request(_ change: SimulatorHomeLayoutChange, udid: String) throws -> SimulatorHomeLayoutStatus {
        if change == .restore, !fileManager.fileExists(atPath: backupDirectory(udid: udid).path) {
            throw TrailError(
                code: .invalidArgument,
                message: "There is no copy of this Simulator's home screen to put back."
            )
        }
        let folder = deviceDirectory(udid: udid)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(change.rawValue.utf8).write(to: pendingURL(udid: udid), options: .atomic)
        return status(udid: udid)
    }

    /// Takes back the waiting change, before any boot applied it.
    @discardableResult
    func cancelPending(udid: String) throws -> SimulatorHomeLayoutStatus {
        let url = pendingURL(udid: udid)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
        return status(udid: udid)
    }

    /// Applies the waiting change. The caller's contract: the device is down, about to boot.
    /// A change that fails stays pending for the next boot, and the boot goes on.
    @discardableResult
    func applyPending(udid: String) -> SimulatorHomeLayoutChange? {
        guard let change = pending(udid: udid) else { return nil }
        do {
            switch change {
            case .clearAppleWidgets:
                let removed = try clearAppleWidgets(udid: udid)
                IOSSimulatorLog.runtime.notice(
                    "Cleared \(removed, privacy: .public) Apple widget(s) from the home screen of \(udid, privacy: .id), as the person asked."
                )
            case .restore:
                try restore(udid: udid)
                IOSSimulatorLog.runtime.notice(
                    "Put back the home screen of \(udid, privacy: .id) from before its Apple widgets were cleared."
                )
            }
            try fileManager.removeItem(at: pendingURL(udid: udid))
            return change
        } catch {
            IOSSimulatorLog.runtime.notice(
                "Could not apply the home screen change \(change, privacy: .public) to \(udid, privacy: .id); it stays pending. cause=\(error: error)"
            )
            return nil
        }
    }

    private func clearAppleWidgets(udid: String) throws -> Int {
        let backup = backupDirectory(udid: udid)
        // A copy already there is the layout from before the first clear: the one to keep.
        let keepsEarlierCopy = fileManager.fileExists(atPath: backup.path)
        if !keepsEarlierCopy {
            try fileManager.createDirectory(at: backup, withIntermediateDirectories: true)
        }
        var removed = 0
        for name in Self.layoutFiles {
            let url = springBoardDirectory(udid: udid).appendingPathComponent(name)
            guard fileManager.fileExists(atPath: url.path) else { continue }
            guard let layout = Self.readLayout(url) else {
                throw TrailError(code: .internal, message: "\(name) is not a layout Trail can read.")
            }
            if !keepsEarlierCopy {
                try fileManager.copyItem(at: url, to: backup.appendingPathComponent(name))
            }
            let stripped = Self.strippingAppleWidgets(from: layout)
            if name == "IconState.plist" { removed = stripped.removed }
            let data = try PropertyListSerialization.data(
                fromPropertyList: stripped.layout,
                format: .binary,
                options: 0
            )
            try data.write(to: url, options: .atomic)
        }
        return removed
    }

    private func restore(udid: String) throws {
        let backup = backupDirectory(udid: udid)
        for name in Self.layoutFiles {
            let saved = backup.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: saved.path) else { continue }
            let url = springBoardDirectory(udid: udid).appendingPathComponent(name)
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
            try fileManager.copyItem(at: saved, to: url)
        }
        try fileManager.removeItem(at: backup)
    }

    // MARK: - The layout, kept pure for tests

    static func appleWidgetCount(in layout: [String: Any]) -> Int {
        entries(of: layout).reduce(0) { count, entry in
            count + widgetOwners(of: entry).filter(isApple).count
        }
    }

    /// The layout without Apple's widgets, and how many were taken out.
    static func strippingAppleWidgets(from layout: [String: Any]) -> (layout: [String: Any], removed: Int) {
        var result = layout
        var removed = 0
        func strip(_ list: [Any]) -> [Any] {
            list.compactMap { entry -> Any? in
                guard var widget = entry as? [String: Any], widget["iconType"] as? String == "custom" else {
                    return entry
                }
                if let elements = widget["elements"] as? [[String: Any]] {
                    let kept = elements.filter { !isApple(owner(of: $0)) }
                    removed += elements.count - kept.count
                    guard !kept.isEmpty else { return nil }
                    widget["elements"] = kept
                    return widget
                }
                guard isApple(owner(of: widget)) else { return entry }
                removed += 1
                return nil
            }
        }
        if let pages = layout["iconLists"] as? [[Any]] {
            result["iconLists"] = pages.map(strip)
        }
        if let today = layout["today"] as? [Any] {
            result["today"] = strip(today)
        }
        return (result, removed)
    }

    private static func entries(of layout: [String: Any]) -> [Any] {
        ((layout["iconLists"] as? [[Any]]) ?? []).flatMap { $0 } + ((layout["today"] as? [Any]) ?? [])
    }

    private static func widgetOwners(of entry: Any) -> [String?] {
        guard let widget = entry as? [String: Any], widget["iconType"] as? String == "custom" else {
            return []
        }
        if let elements = widget["elements"] as? [[String: Any]] {
            return elements.map(owner)
        }
        return [owner(of: widget)]
    }

    private static func owner(of widget: [String: Any]) -> String? {
        (widget["containerBundleIdentifier"] as? String) ?? (widget["bundleIdentifier"] as? String)
    }

    private static func isApple(_ owner: String?) -> Bool {
        owner?.hasPrefix("com.apple.") ?? false
    }

    private static func readLayout(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let layout = plist as? [String: Any]
        else {
            IOSSimulatorLog.runtime.debug(
                "A home screen layout did not parse. path=\(url.path, privacy: .private)"
            )
            return nil
        }
        return layout
    }

    // MARK: - Where things are

    private func springBoardDirectory(udid: String) -> URL {
        deviceDataDirectory(udid).appendingPathComponent("Library/SpringBoard", isDirectory: true)
    }

    private func deviceDirectory(udid: String) -> URL {
        directory.appendingPathComponent(udid, isDirectory: true)
    }

    private func pendingURL(udid: String) -> URL {
        deviceDirectory(udid: udid).appendingPathComponent("pending")
    }

    private func backupDirectory(udid: String) -> URL {
        deviceDirectory(udid: udid).appendingPathComponent("backup", isDirectory: true)
    }
}
