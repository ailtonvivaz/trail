import Darwin
import Foundation
import TrailLogging

/// Signals when a Simulator runtime may have been installed or removed outside Trail (Xcode's
/// Components pane, `xcodebuild -downloadPlatform` in a terminal, `simctl runtime delete`).
///
/// CoreSimulator keeps no file Trail may read for this, so the signal is the directory entries of
/// the places runtimes land: the disk images (`Images`, with its `images.plist`), the mounted
/// volumes (`Volumes`) and the downloaded assets (`MobileAsset`). Only the top level of each folder
/// is watched and stamped (entry names, inode, size, modification time from `stat`): no content
/// is read and nothing is scanned, since a runtime is gigabytes. A folder that does not exist (or
/// that Trail cannot open) is covered by its nearest existing parent.
///
/// A runtime install is a burst of writes, so one event waits `settleSeconds` for quiet before the
/// folders are stamped again; the stream yields only when a stamp changed. `DispatchSource`
/// file-system sources (kqueue), every descriptor `O_EVTONLY` and closed by its source's cancel
/// handler; ending the stream closes them all. All mutable state lives on `queue`.
public final class IOSSimulatorRuntimeWatcher: @unchecked Sendable {
    public static let defaultFolders: [URL] = [
        URL(fileURLWithPath: "/Library/Developer/CoreSimulator/Images", isDirectory: true),
        URL(fileURLWithPath: "/Library/Developer/CoreSimulator/Volumes", isDirectory: true),
        URL(fileURLWithPath: "/System/Library/AssetsV2/com_apple_MobileAsset_iOSSimulatorRuntime", isDirectory: true),
    ]

    /// An install writes for minutes in bursts; one look after this much quiet.
    public static let settleSeconds: Double = 1.0

    private static let logger = TrailLogger(.ios, "runtime-watch")

    private struct EntryStamp: Hashable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    private let folders: [URL]
    private let settle: Double
    private let queue = DispatchQueue(label: "app.vivaz.trail.ios-runtime-watch")
    private let continuation: AsyncStream<Void>.Continuation
    private var sources: [any DispatchSourceFileSystemObject] = []
    private var stamp: [String: [String: EntryStamp]] = [:]
    private var settleScheduled = false
    private var stopped = false

    /// A stream that yields once per settled batch of changes (latest-only) until it is dropped or
    /// its consumer is cancelled, which closes every descriptor.
    public static func changes(
        folders: [URL] = IOSSimulatorRuntimeWatcher.defaultFolders,
        settleSeconds: Double = IOSSimulatorRuntimeWatcher.settleSeconds
    ) -> AsyncStream<Void> {
        start(folders: folders, settleSeconds: settleSeconds).changes
    }

    static func start(
        folders: [URL],
        settleSeconds: Double
    ) -> (changes: AsyncStream<Void>, watcher: IOSSimulatorRuntimeWatcher) {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watcher = IOSSimulatorRuntimeWatcher(
            folders: folders,
            settle: settleSeconds,
            continuation: continuation
        )
        watcher.begin()
        continuation.onTermination = { @Sendable _ in watcher.stop() }
        return (stream, watcher)
    }

    private init(folders: [URL], settle: Double, continuation: AsyncStream<Void>.Continuation) {
        self.folders = folders.map(\.standardizedFileURL)
        self.settle = settle
        self.continuation = continuation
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
        Self.logger.debug("Runtime watch stopped")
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
        var watched = Set<String>()
        for folder in folders {
            let target = isDirectory(folder) ? folder : nearestExistingAncestor(of: folder)
            guard let target else {
                Self.logger.debug(
                    "Runtime folder and its ancestors are missing; folder=\(folder.path, privacy: .private)"
                )
                continue
            }
            if watched.insert(target.path).inserted { watch(target) }
        }
    }

    private func watch(_ folder: URL) {
        let descriptor = Darwin.open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else {
            // Unreadable (a protected folder): the other folders still signal.
            Self.logger.debug(
                "Runtime folder could not be watched; folder=\(folder.path, privacy: .private) errno=\(Int(errno), privacy: .public)"
            )
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .link, .extend],
            queue: queue
        )
        source.setEventHandler { [weak self] in self?.scheduleSettle() }
        source.setCancelHandler { Darwin.close(descriptor) }
        sources.append(source)
        source.resume()
    }

    private func scheduleSettle() {
        guard !stopped, !settleScheduled else { return }
        settleScheduled = true
        queue.asyncAfter(deadline: .now() + settle) { [weak self] in self?.settleNow() }
    }

    private func settleNow() {
        settleScheduled = false
        guard !stopped else { return }
        // A folder may have appeared or been replaced: watch what exists now.
        rearm()
        let current = currentStamp()
        guard current != stamp else { return }
        stamp = current
        continuation.yield(())
    }

    // MARK: Looking (on `queue`)

    /// Top-level entries of each folder by `stat` only; a folder that cannot be listed counts as empty.
    private func currentStamp() -> [String: [String: EntryStamp]] {
        var result: [String: [String: EntryStamp]] = [:]
        for folder in folders {
            guard isDirectory(folder) else { continue }
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            } catch {
                Self.logger.debug(
                    "Runtime folder could not be listed; folder=\(folder.path, privacy: .private) error=\(String(describing: error), privacy: .private)"
                )
                continue
            }
            var entries: [String: EntryStamp] = [:]
            for name in names {
                var info = stat()
                guard lstat(folder.appendingPathComponent(name).path, &info) == 0 else { continue }
                entries[name] = EntryStamp(
                    inode: UInt64(info.st_ino),
                    size: Int64(info.st_size),
                    modifiedSeconds: info.st_mtimespec.tv_sec,
                    modifiedNanoseconds: info.st_mtimespec.tv_nsec
                )
            }
            result[folder.path] = entries
        }
        return result
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func nearestExistingAncestor(of url: URL) -> URL? {
        var probe = url.deletingLastPathComponent()
        while probe.pathComponents.count > 1 {
            if isDirectory(probe) { return probe }
            probe = probe.deletingLastPathComponent()
        }
        return nil
    }
}
