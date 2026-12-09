import Foundation
import TrailInstallation
import TrailLogging
import TrailRuntime
import TrailTools

extension ObservationTopicRegistry {
    /// `commandLink` (global, state): the managed `trail` command link in the user's terminal folder
    /// (`~/.local/bin/trail`) as `TrailCommandLinkStatus` describes it, evaluated against this
    /// daemon's own installation (daemon and clients are the same build). Events only, no timer:
    /// the link's folder is watched (an entry comes, goes or is renamed: `trail cli install|remove`,
    /// the Desktop, anyone) and so is the folder of the link's target (the Trail it points to
    /// removed, moved or replaced). A folder that does not exist is watched through its nearest
    /// existing parent. Where the host has no folder events (not macOS) the topic reads once.
    static func commandLink(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "commandLink",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<TrailCommandLinkStatus>(values: {
                SignaledObservationSource(
                    name: "commandLink",
                    safetyInterval: nil,
                    debounce: .milliseconds(150),
                    signals: { application.commandLinkChanges() ?? AsyncStream { $0.finish() } },
                    read: { TrailCommandLinkStatus(link: application.commandLink) }
                ).values()
            })
        }
    }
}

/// Signals when something happens in the folder that holds the command link.
enum CommandLinkChangeSignals {
    fileprivate static let logger = TrailLogger(.daemon, "command-link-signals")

    /// Nil where the host has no folder events or the link has no location (a development build
    /// without `TRAIL_COMMAND_LINK_DIR`).
    static func changes(of link: TrailCommandLink) -> AsyncStream<Void>? {
        guard FileTreeWatcher.isAvailable, link.location != nil else { return nil }
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // The first watchers start before this returns: the observation subscribes to the signals
        // before its first read, so a change right after that read is never missed.
        let initial = watchedFolders(for: link)
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let first = Watching(folders: initial, wake: wake)
        guard !first.isEmpty else {
            logger.debug("Command link folder could not be watched")
            return nil
        }
        let task = Task { [first] in
            var watching = first
            for await _ in wakes {
                continuation.yield()
                // What is worth watching follows the link: a new target, a folder that now exists.
                let desired = watchedFolders(for: link)
                guard desired != watching.requested else { continue }
                watching.cancel()
                watching = Watching(folders: desired, wake: wake)
                // Started after the change that moved it: read once more for what came in between.
                continuation.yield()
            }
            watching.cancel()
            continuation.finish()
        }
        continuation.onTermination = { _ in
            task.cancel()
            wake.finish()
        }
        return stream
    }

    /// The folders whose entries tell the link changed: its own folder and the folder of its target,
    /// each through its nearest existing parent while it does not exist.
    static func watchedFolders(for link: TrailCommandLink) -> [URL] {
        var folders: [URL] = []
        if let folder = link.location?.deletingLastPathComponent() {
            folders.append(nearestExistingFolder(of: folder))
        }
        if let target = link.linkTarget {
            // The target's folder and, inside an app bundle, every folder up to the one that holds
            // the `.app`: trashing the bundle removes the whole chain at once, and only the folder
            // that holds it sees that as an entry going away.
            var chain = [target.deletingLastPathComponent()]
            let components = target.pathComponents
            if let bundleIndex = components.lastIndex(where: { $0.hasSuffix(".app") }) {
                let bundle = URL(fileURLWithPath: "/" + components[1...bundleIndex].joined(separator: "/"))
                var folder = chain[0]
                while folder.path != bundle.path, folder.pathComponents.count > 1 {
                    folder = folder.deletingLastPathComponent()
                    chain.append(folder)
                }
                chain.append(bundle.deletingLastPathComponent())
            }
            for folder in chain {
                let existing = nearestExistingFolder(of: folder)
                if !folders.contains(existing) { folders.append(existing) }
            }
        }
        return folders
    }

    /// One FSEvents stream per folder, each forwarding into `wake` until cancelled.
    private struct Watching: Sendable {
        /// What was asked for, watched or not: compared with the next wish, so a folder that cannot
        /// be watched does not restart every watcher on each change.
        let requested: [URL]
        let folders: [URL]
        private let forwarders: [Task<Void, Never>]

        var isEmpty: Bool { forwarders.isEmpty }

        init(folders: [URL], wake: AsyncStream<Void>.Continuation) {
            var watched: [URL] = []
            var tasks: [Task<Void, Never>] = []
            for folder in folders {
                guard let signals = FileTreeWatcher.changes(of: folder, depth: .entries, label: "command-link") else {
                    CommandLinkChangeSignals.logger.debug(
                        "Command link folder could not be watched",
                        ["path": .private(folder.path)]
                    )
                    continue
                }
                watched.append(folder)
                tasks.append(Task {
                    for await _ in signals { wake.yield() }
                })
            }
            requested = folders
            self.folders = watched
            forwarders = tasks
        }

        func cancel() { forwarders.forEach { $0.cancel() } }
    }

    /// `folder` itself when it exists, otherwise the closest parent that does.
    static func nearestExistingFolder(of folder: URL) -> URL {
        var candidate = folder
        var isDirectory: ObjCBool = false
        while !(FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            candidate = parent
        }
        return candidate
    }
}

extension DaemonApplication {
    /// A signal per change in the command link's folder; nil where there is no way to watch it.
    nonisolated func commandLinkChanges() -> AsyncStream<Void>? {
        CommandLinkChangeSignals.changes(of: commandLink)
    }
}
