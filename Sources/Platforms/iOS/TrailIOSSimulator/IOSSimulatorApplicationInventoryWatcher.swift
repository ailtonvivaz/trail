import Darwin
import Foundation

/// "An application was installed or removed" on a Simulator, from the host folder its bundles
/// live in (`data/Containers/Bundle/Application`, one folder per installed app): a `DispatchSource`
/// on that folder, no process spawned. Until the folder exists (no app installed yet) its nearest
/// existing ancestor inside the device folder is watched, and the watch moves down once it does.
enum IOSSimulatorApplicationInventoryWatcher {
    static func changes(udid: String) -> AsyncStream<Void> {
        let device = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
            .appendingPathComponent(udid, isDirectory: true)
        let bundles = device.appendingPathComponent("data/Containers/Bundle/Application", isDirectory: true)
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let watch = IOSSimulatorFolderWatch(
            target: bundles,
            boundary: device,
            queueLabel: "app.vivaz.trail.ios-application-inventory"
        ) { continuation.yield() }
        continuation.onTermination = { _ in watch.stop() }
        watch.start()
        return stream
    }
}

/// A `DispatchSource` on a host folder (or its nearest existing ancestor inside `boundary`, moving
/// down as the folder appears). `isRelevant` lets a caller drop events that did not change what it
/// cares about (a sibling file written in the same folder).
final class IOSSimulatorFolderWatch: @unchecked Sendable {
    private let target: URL
    private let boundary: URL
    private let onChange: @Sendable () -> Void
    private let isRelevant: @Sendable () -> Bool
    private let queue: DispatchQueue
    private var source: DispatchSourceFileSystemObject?
    private var stopped = false

    init(
        target: URL,
        boundary: URL,
        queueLabel: String,
        isRelevant: @escaping @Sendable () -> Bool = { true },
        onChange: @escaping @Sendable () -> Void
    ) {
        self.queue = DispatchQueue(label: queueLabel)
        self.isRelevant = isRelevant
        self.target = target.standardizedFileURL
        self.boundary = boundary.standardizedFileURL
        self.onChange = onChange
    }

    func start() {
        queue.async { self.arm() }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.source?.cancel()
            self.source = nil
        }
    }

    /// Watches the folder, or its nearest existing ancestor (never above `boundary`).
    private func arm() {
        guard !stopped else { return }
        source?.cancel()
        source = nil
        var folder = target
        while !FileManager.default.fileExists(atPath: folder.path) {
            guard folder.path.count > boundary.path.count else {
                IOSSimulatorLog.runtime.debug("Application inventory folder and ancestors missing; no watch")
                return
            }
            folder = folder.deletingLastPathComponent()
        }
        let descriptor = Darwin.open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else {
            IOSSimulatorLog.runtime.debug("Application inventory folder not watchable errno=\(errno, privacy: .public)")
            return
        }
        let watching = folder
        let next = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename],
            queue: queue
        )
        next.setEventHandler { [weak self] in
            guard let self else { return }
            // The folder appeared below an ancestor, or was replaced: watch it again.
            if watching != self.target || !FileManager.default.fileExists(atPath: watching.path) {
                self.arm()
            }
            if watching == self.target || FileManager.default.fileExists(atPath: self.target.path) {
                if self.isRelevant() { self.onChange() }
            }
        }
        next.setCancelHandler { close(descriptor) }
        next.resume()
        source = next
    }
}
