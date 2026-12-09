import Darwin
import Foundation
import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: PermissionsChangeObserving {
    /// One read spawns several processes (`simctl get_app_container`, `plutil`, `sqlite3`, the
    /// notification helper inside the Simulator); the file-system signal carries the changes.
    public var permissionsSafetyInterval: Duration { .seconds(30) }

    /// Signals on writes to the host files every permission read comes from: `TCC.db` (and its
    /// WAL), locationd's `clients.plist` and SpringBoard's `VersionedSectionInfo.plist`, all under
    /// the device's data directory. The paths follow from the UDID, so no process is spawned, not
    /// even once. A signal is any change there, not only this application's: the reader drops an
    /// unchanged list.
    public func permissionChanges(
        bundleID: String,
        for context: ToolSessionContext
    ) async throws -> AsyncStream<Void> {
        try PermissionContract.validate(bundleID: bundleID)
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator Tools provider cannot serve this device namespace."
            )
        }
        let data = IOSSimulatorNotificationSettingsController.simulatorDataDirectory(
            udid: context.deviceID.nativeIdentifier
        )
        return IOSSimulatorPermissionsChangeWatcher.open(
            targets: IOSSimulatorPermissionsChangeWatcher.permissionTargets(simulatorDataDirectory: data),
            boundary: data,
            label: context.deviceID.nativeIdentifier
        )
    }
}

/// Watches folders and files for changes with `DispatchSource` file-system sources (kqueue
/// vnode events), the pattern of `IOSSimulatorCrashWatcher`'s report folders.
///
/// A folder source alone misses changes: SQLite in WAL mode appends to an existing `-wal` file
/// (no entry of the folder changes), so each present file is watched too. A folder source sees
/// files created, removed or atomically replaced (plists are written to a temporary file and
/// renamed); every event re-arms the sources, so file sources follow the new inodes. A folder
/// that does not exist yet is covered by its nearest existing ancestor (never above `boundary`)
/// until it appears.
///
/// An event is a signal only when the watched files changed: their identity, size and
/// modification time (an empty or missing WAL count the same). The permission read itself opens
/// `TCC.db` with `sqlite3`, which may create and remove an empty WAL; without this check each
/// read would signal the next one.
///
/// Every descriptor is opened `O_EVTONLY` and closed by its source's cancel handler; stopping the
/// stream cancels them all. All mutable state lives on `queue`.
final class IOSSimulatorPermissionsChangeWatcher: @unchecked Sendable {
    struct Target: Sendable, Hashable {
        let directory: URL
        let files: [String]
    }

    /// The host folders and files behind the permissions the iOS Simulator provider reads.
    static func permissionTargets(simulatorDataDirectory data: URL) -> [Target] {
        [
            Target(
                directory: data.appendingPathComponent("Library/TCC", isDirectory: true),
                files: ["TCC.db", "TCC.db-wal"]
            ),
            Target(
                directory: data.appendingPathComponent("Library/Caches/locationd", isDirectory: true),
                files: ["clients.plist"]
            ),
            Target(
                directory: data.appendingPathComponent("Library/BulletinBoard", isDirectory: true),
                files: ["VersionedSectionInfo.plist"]
            ),
        ]
    }

    /// Events come in bursts (an atomic replace is a create and a rename): one re-arm and one
    /// look at the files per burst.
    static let settleSeconds: Double = 0.05

    private static let logger = TrailLogger(.ios, "permissions-watch")

    /// What a watched file looks like on disk; equal stamps mean nothing a read sees changed.
    private struct FileStamp: Hashable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    private let targets: [Target]
    private let boundary: URL
    private let label: String
    private let queue: DispatchQueue
    private let continuation: AsyncStream<Void>.Continuation
    private var sources: [any DispatchSourceFileSystemObject] = []
    private var stamps: [String: FileStamp] = [:]
    private var settleScheduled = false
    private var stopped = false

    /// A stream that yields once per batch of changes (latest-only) until it is dropped or its
    /// consumer is cancelled, which closes every descriptor.
    static func open(targets: [Target], boundary: URL, label: String) -> AsyncStream<Void> {
        start(targets: targets, boundary: boundary, label: label).changes
    }

    /// The same, with the watcher (tests look at its descriptors).
    static func start(
        targets: [Target],
        boundary: URL,
        label: String
    ) -> (changes: AsyncStream<Void>, watcher: IOSSimulatorPermissionsChangeWatcher) {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watcher = IOSSimulatorPermissionsChangeWatcher(
            targets: targets,
            boundary: boundary,
            label: label,
            continuation: continuation
        )
        watcher.begin()
        continuation.onTermination = { @Sendable _ in watcher.stop() }
        return (stream, watcher)
    }

    private init(
        targets: [Target],
        boundary: URL,
        label: String,
        continuation: AsyncStream<Void>.Continuation
    ) {
        self.targets = targets
        self.boundary = boundary.standardizedFileURL
        self.label = label
        self.continuation = continuation
        queue = DispatchQueue(label: "app.vivaz.trail.ios-permissions-watch.\(label)")
    }

    /// The number of descriptors open now (tests check that stopping closes them all).
    var openSourceCount: Int {
        queue.sync { sources.count }
    }

    func stop() {
        let wasRunning = queue.sync { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            for source in sources { source.cancel() }
            sources.removeAll()
            return true
        }
        guard wasRunning else { return }
        Self.logger.debug("Permission change watch stopped for \(self.label, privacy: .private)")
        continuation.finish()
    }

    private func begin() {
        queue.sync {
            rearm()
            stamps = currentStamps()
        }
    }

    // MARK: Sources (on `queue`)

    private func rearm() {
        guard !stopped else { return }
        for source in sources { source.cancel() }
        sources.removeAll()
        var watched: Set<String> = []
        for target in targets {
            let directory = target.directory.standardizedFileURL
            if isDirectory(directory) {
                watch(directory, folder: true, watched: &watched)
                for name in target.files {
                    let file = directory.appendingPathComponent(name, isDirectory: false)
                    if FileManager.default.fileExists(atPath: file.path) {
                        watch(file, folder: false, watched: &watched)
                    }
                }
            } else if let ancestor = nearestExistingAncestor(of: directory) {
                watch(ancestor, folder: true, watched: &watched)
            } else {
                Self.logger.debug(
                    "Permission source folder and its ancestors are missing for \(self.label, privacy: .private); folder=\(directory.path, privacy: .private)"
                )
            }
        }
    }

    private func watch(_ url: URL, folder: Bool, watched: inout Set<String>) {
        guard watched.insert(url.path).inserted else { return }
        let descriptor = Darwin.open(url.path, O_EVTONLY)
        guard descriptor >= 0 else {
            Self.logger.debug(
                "Permission source not watchable for \(self.label, privacy: .private); path=\(url.path, privacy: .private) errno=\(errno, privacy: .public)"
            )
            return
        }
        let mask: DispatchSource.FileSystemEvent = folder
            ? [.write, .delete, .rename]
            : [.write, .extend, .delete, .rename]
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: mask,
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.scheduleSettle()
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        sources.append(source)
    }

    private func scheduleSettle() {
        guard !settleScheduled, !stopped else { return }
        settleScheduled = true
        queue.asyncAfter(deadline: .now() + Self.settleSeconds) { [weak self] in
            self?.settle()
        }
    }

    /// Re-arms on the current inodes first, then compares the files: a write that lands in
    /// between is either seen by the comparison or fires a new source.
    private func settle() {
        settleScheduled = false
        guard !stopped else { return }
        rearm()
        let current = currentStamps()
        guard current != stamps else { return }
        stamps = current
        continuation.yield()
    }

    private func currentStamps() -> [String: FileStamp] {
        var stamps: [String: FileStamp] = [:]
        for target in targets {
            for name in target.files {
                let path = target.directory.appendingPathComponent(name, isDirectory: false).path
                var info = stat()
                guard stat(path, &info) == 0 else { continue }
                // An empty write-ahead log holds nothing a read sees: same as no log at all.
                if name.hasSuffix("-wal"), info.st_size == 0 { continue }
                stamps[path] = FileStamp(
                    inode: UInt64(info.st_ino),
                    size: Int64(info.st_size),
                    modifiedSeconds: Int(info.st_mtimespec.tv_sec),
                    modifiedNanoseconds: Int(info.st_mtimespec.tv_nsec)
                )
            }
        }
        return stamps
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private func nearestExistingAncestor(of url: URL) -> URL? {
        var candidate = url.deletingLastPathComponent().standardizedFileURL
        while candidate.path.hasPrefix(boundary.path) {
            if isDirectory(candidate) { return candidate }
            if candidate.path == boundary.path { return nil }
            candidate = candidate.deletingLastPathComponent().standardizedFileURL
        }
        return nil
    }
}
