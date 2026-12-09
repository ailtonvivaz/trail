import Darwin
import Foundation
import TrailLogging

/// Signals when CoreSimulator's device set may have changed, from the host files it writes:
/// `device_set.plist` and each device's folder and `device.plist` (whose `state` key moves on
/// boot and shutdown) under `~/Library/Developer/CoreSimulator/Devices`. A device created or
/// deleted adds or removes a folder there. No process is spawned and CoreSimulator is not asked.
///
/// `DispatchSource` file-system sources (kqueue vnode events), the pattern of
/// `IOSSimulatorPermissionsChangeWatcher`: each folder is watched for entries created, removed or
/// renamed (a plist written atomically lands by rename), each plist for writes in place. Every
/// burst re-arms the sources, so new devices and replaced files are followed. A device set that
/// does not exist yet is covered by its nearest existing ancestor (never above `boundary`).
///
/// An event is a signal only when what discovery reads changed: the device folders present and
/// the plists' identity, size and modification time. A write under a device's `data` folder
/// (apps, caches) touches none of them.
///
/// Every descriptor is opened `O_EVTONLY` and closed by its source's cancel handler; stopping the
/// stream cancels them all. All mutable state lives on `queue`.
public final class IOSSimulatorDeviceSetWatcher: @unchecked Sendable {
    /// CoreSimulator's default device set, the one `simctl` and Xcode use.
    public static var defaultDeviceSet: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
    }

    static let deviceSetFile = "device_set.plist"
    static let deviceFile = "device.plist"
    /// A boot rewrites several files in a row: one re-arm and one look per burst.
    static let settleSeconds: Double = 0.05

    private static let logger = TrailLogger(.ios, "device-set-watch")

    private struct FileStamp: Hashable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    /// What discovery reads of the set, as far as the file system shows it.
    private struct SetStamp: Equatable {
        var devices: Set<String> = []
        var files: [String: FileStamp] = [:]
    }

    private let deviceSet: URL
    private let boundary: URL
    private let queue = DispatchQueue(label: "app.vivaz.trail.ios-device-set-watch")
    private let continuation: AsyncStream<Void>.Continuation
    private var sources: [any DispatchSourceFileSystemObject] = []
    private var stamp = SetStamp()
    private var settleScheduled = false
    private var stopped = false

    /// A stream that yields once per batch of changes (latest-only) until it is dropped or its
    /// consumer is cancelled, which closes every descriptor.
    public static func changes(
        deviceSet: URL = IOSSimulatorDeviceSetWatcher.defaultDeviceSet,
        boundary: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AsyncStream<Void> {
        start(deviceSet: deviceSet, boundary: boundary).changes
    }

    /// The same, with the watcher (tests look at its descriptors).
    static func start(
        deviceSet: URL,
        boundary: URL
    ) -> (changes: AsyncStream<Void>, watcher: IOSSimulatorDeviceSetWatcher) {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watcher = IOSSimulatorDeviceSetWatcher(
            deviceSet: deviceSet,
            boundary: boundary,
            continuation: continuation
        )
        watcher.begin()
        continuation.onTermination = { @Sendable _ in watcher.stop() }
        return (stream, watcher)
    }

    private init(
        deviceSet: URL,
        boundary: URL,
        continuation: AsyncStream<Void>.Continuation
    ) {
        self.deviceSet = deviceSet.standardizedFileURL
        self.boundary = boundary.standardizedFileURL
        self.continuation = continuation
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
        Self.logger.debug("Device set watch stopped")
        continuation.finish()
    }

    private func begin() {
        queue.sync {
            rearm()
            stamp = currentStamp()
        }
    }

    // MARK: Sources (on `queue`)

    private func rearm() {
        guard !stopped else { return }
        for source in sources { source.cancel() }
        sources.removeAll()
        guard isDirectory(deviceSet) else {
            if let ancestor = nearestExistingAncestor(of: deviceSet) {
                watch(ancestor, folder: true)
            } else {
                Self.logger.debug(
                    "Device set and its ancestors are missing; folder=\(self.deviceSet.path, privacy: .private)"
                )
            }
            return
        }
        watch(deviceSet, folder: true)
        watchIfPresent(deviceSet.appendingPathComponent(Self.deviceSetFile, isDirectory: false))
        for udid in deviceFolders() {
            let folder = deviceSet.appendingPathComponent(udid, isDirectory: true)
            watch(folder, folder: true)
            watchIfPresent(folder.appendingPathComponent(Self.deviceFile, isDirectory: false))
        }
    }

    private func watchIfPresent(_ file: URL) {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        watch(file, folder: false)
    }

    private func watch(_ url: URL, folder: Bool) {
        let descriptor = Darwin.open(url.path, O_EVTONLY)
        guard descriptor >= 0 else {
            Self.logger.debug(
                "Device set path not watchable; path=\(url.path, privacy: .private) errno=\(errno, privacy: .public)"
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

    /// Re-arms on the current folders and inodes first, then compares: a write that lands in
    /// between is either seen by the comparison or fires a new source.
    private func settle() {
        settleScheduled = false
        guard !stopped else { return }
        rearm()
        let current = currentStamp()
        guard current != stamp else { return }
        stamp = current
        continuation.yield()
    }

    private func currentStamp() -> SetStamp {
        var stamp = SetStamp()
        guard isDirectory(deviceSet) else { return stamp }
        stamp.devices = Set(deviceFolders())
        var paths = [deviceSet.appendingPathComponent(Self.deviceSetFile, isDirectory: false).path]
        for udid in stamp.devices {
            paths.append(
                deviceSet.appendingPathComponent(udid, isDirectory: true)
                    .appendingPathComponent(Self.deviceFile, isDirectory: false).path
            )
        }
        for path in paths {
            var info = stat()
            guard stat(path, &info) == 0 else { continue }
            stamp.files[path] = FileStamp(
                inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                modifiedSeconds: Int(info.st_mtimespec.tv_sec),
                modifiedNanoseconds: Int(info.st_mtimespec.tv_nsec)
            )
        }
        return stamp
    }

    /// The device folders of the set (named by UDID); `.DS_Store` and other files are not devices.
    private func deviceFolders() -> [String] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: deviceSet.path)
        } catch {
            Self.logger.debug(
                "Device set not listable; folder=\(self.deviceSet.path, privacy: .private) cause=\(String(describing: error), privacy: .private)"
            )
            return []
        }
        return names.filter { name in
            UUID(uuidString: name) != nil
                && isDirectory(deviceSet.appendingPathComponent(name, isDirectory: true))
        }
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
