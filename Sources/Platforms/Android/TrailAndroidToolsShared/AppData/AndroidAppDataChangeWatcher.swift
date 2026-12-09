import Foundation
import Synchronization
import TrailAndroidShared
import TrailLogging
import TrailRuntime
import TrailTools

/// The App Data change signal on Android: toybox `inotifyd` run as the application (`run-as`), so the kernel tells which of its
/// data folders changed. FileObserver in the Runner cannot see another app's sandbox; `run-as` can.
///
/// Measured on API 36 (`runas_app` SELinux domain): a SharedPreferences write, a
/// SQLite `-wal` write and a folder born in the data root all arrive as one line each
/// (`<event>\t<folder>\t<name>`); a file inside a sub-folder of a watched folder does not, so every
/// source folder is watched itself. A folder that does not exist makes `inotifyd` exit, so the
/// remote script lists only the folders present. `adb shell -tt` ties the remote `inotifyd` to the
/// local `adb`: without a pty it outlived the observation until its next event.
enum AndroidAppDataInotify {
    /// Folders App Data reads from: every write there is a change.
    static let contentDirectories = ["shared_prefs", "databases", "files/mmkv"]
    /// Folders whose children are the content folders: a birth or a removal there changes which
    /// folders must be watched, so the watcher ends and the observation opens it again. Only the
    /// names listed count: apps write and rename plain files in both all the time.
    static let structureDirectories: [String: Set<String>] = [
        ".": ["shared_prefs", "databases", "files"],
        "files": ["mmkv"],
    ]

    /// modify, close-after-write, create, delete, moved from/to (SharedPreferences renames its
    /// backup), the folder itself deleted or moved, and "unwatchable".
    static let contentMask = "cwndmyDMx"
    /// Only what changes the folder set.
    static let structureMask = "ndmyDMx"

    enum Event: Equatable {
        /// A file in a source folder changed: read again.
        case content
        /// A folder came or went, or a watched folder itself is gone: read again and reopen.
        case structure
    }

    /// The remote command for `adb shell -tt`: one argument, run as the application, `exec` so
    /// the pty's hang-up reaches `inotifyd` itself. `applicationID` must already be validated (it
    /// is quoted anyway).
    static func remoteCommand(applicationID: String) -> String {
        let content = contentDirectories.joined(separator: " ")
        let structure = structureDirectories.keys.sorted().joined(separator: " ")
        let script = [
            "set --",
            "for d in \(content); do [ -d \"$d\" ] && set -- \"$@\" \"$d:\(contentMask)\"; done",
            "for d in \(structure); do [ -d \"$d\" ] && set -- \"$@\" \"$d:\(structureMask)\"; done",
            "exec inotifyd - \"$@\"",
        ].joined(separator: "; ")
        return [
            "run-as", AndroidAppDataShell.quote(applicationID),
            "sh", "-c", AndroidAppDataShell.quote(script),
        ].joined(separator: " ")
    }

    /// Whether `line` is an `inotifyd -` event line at all (`<event letters>\t<folder>…`), as
    /// opposed to a diagnostic on the merged stderr (`run-as` refusing, `inotifyd` complaining).
    static func isEventLine(_ line: String) -> Bool {
        let fields = line.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count >= 2, let events = fields.first, !events.isEmpty else { return false }
        return events.allSatisfy { "acew0rDMuoxndmy".contains($0) }
    }

    /// Classifies one `inotifyd -` line (`<events>\t<folder>[\t<name>]`, a pty adds `\r`); nil for
    /// anything else (a diagnostic on the merged stderr, a plain file in a structure folder).
    static func event(_ line: String) -> Event? {
        let fields = line.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count >= 2, let events = fields.first, !events.isEmpty else { return nil }
        let folder = String(fields[1])
        if let children = structureDirectories[folder] {
            // The structure folder itself went away, or one of the content folders came or went.
            if fields.count == 2 { return .structure }
            return children.contains(String(fields[2])) ? .structure : nil
        }
        guard contentDirectories.contains(folder) else { return nil }
        // The watched folder itself deleted, moved or unwatchable: its watch is gone.
        if events.contains(where: { "DMx".contains($0) }) { return .structure }
        return .content
    }
}

/// One `inotifyd` per (emulator boot, application), shared by every App Data observation of that
/// application and alive only while one subscribes. A content event signals every subscriber; a
/// structure event signals them and ends their streams, so each observation opens the signal again
/// (`SignaledObservationSource` reopens an ended source and reads once) against the new folders.
actor AndroidAppDataChangeHub {
    static let shared = AndroidAppDataChangeHub()

    struct Key: Hashable, Sendable {
        let serial: String
        let bootIdentity: String
        let applicationID: String
    }

    private struct Watch {
        /// Tells this watch from a later one under the same key: a reader that ends late must not
        /// stop its successor.
        let generation: UUID
        let stream: AndroidApplicationContextEventStream
        var subscribers: [UUID: AsyncStream<Void>.Continuation]
        let reader: Task<Void, Never>
    }

    private enum StopReason: String, CaseIterable {
        case foldersChanged = "folders changed"
        case ended
        case failed
        case noSubscriber = "no subscriber"
    }

    private static let logger = TrailLogger(.android, "app-data.changes")
    private let opener: any AndroidApplicationContextEventStreamOpening
    private var watches: [Key: Watch] = [:]

    init(
        opener: any AndroidApplicationContextEventStreamOpening =
            AndroidSubprocessApplicationContextEventStreamOpener(
                streamName: "Android App Data inotifyd",
                bufferLimit: 256,
                // A burst (a migration, many commits) only says "read again": drop, never fail.
                failsOnOverflow: false
            )
    ) {
        self.opener = opener
    }

    func changes(for key: Key, adbPath: String) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id, from: key) }
        }
        if watches[key] != nil {
            watches[key]?.subscribers[id] = continuation
            return stream
        }
        let lines = opener.open(AndroidCommand(
            executable: adbPath,
            arguments: [
                "-s", key.serial, "shell", "-tt",
                AndroidAppDataInotify.remoteCommand(applicationID: key.applicationID),
            ]
        ))
        let generation = UUID()
        let reader = Task { [weak self] in
            var reason = StopReason.ended
            do {
                for try await line in lines.lines {
                    switch AndroidAppDataInotify.event(line) {
                    case .content:
                        await self?.signal(key, generation: generation)
                    case .structure:
                        reason = .foldersChanged
                        await self?.signal(key, generation: generation)
                        await self?.finish(key, generation: generation, reason: reason)
                        return
                    case nil where AndroidAppDataInotify.isEventLine(line):
                        // A plain file in a structure folder: nothing App Data reads.
                        continue
                    case nil:
                        // `run-as` refused (not debuggable) or `inotifyd` complained: the stream ends
                        // right after, and the observation reopens it on its backoff.
                        Self.logger.debug(
                            "App Data watcher printed a non-event line",
                            ["applicationId": .private(key.applicationID), "line": .private(line)]
                        )
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                reason = .failed
                Self.logger.debug(
                    "App Data watcher stream failed",
                    ["applicationId": .private(key.applicationID), "error": .type(of: error)]
                )
            }
            await self?.finish(key, generation: generation, reason: reason)
        }
        watches[key] = Watch(generation: generation, stream: lines, subscribers: [id: continuation], reader: reader)
        Self.logger.debug(
            "App Data watcher started",
            ["serial": .id(key.serial), "applicationId": .private(key.applicationID)]
        )
        return stream
    }

    private func signal(_ key: Key, generation: UUID) {
        guard let watch = watches[key], watch.generation == generation else { return }
        for continuation in watch.subscribers.values {
            continuation.yield()
        }
    }

    /// Ends the watch and every subscriber's stream (each observation opens it again).
    private func finish(_ key: Key, generation: UUID, reason: StopReason) {
        guard watches[key]?.generation == generation, let watch = watches.removeValue(forKey: key) else { return }
        watch.stream.cancel()
        Self.logger.debug(
            "App Data watcher stopped",
            ["serial": .id(key.serial), "applicationId": .private(key.applicationID), "reason": .public(reason)]
        )
        for continuation in watch.subscribers.values {
            continuation.finish()
        }
    }

    private func unsubscribe(_ id: UUID, from key: Key) {
        guard var watch = watches[key], watch.subscribers.removeValue(forKey: id) != nil else { return }
        if watch.subscribers.isEmpty {
            watches.removeValue(forKey: key)
            watch.reader.cancel()
            watch.stream.cancel()
            Self.logger.debug(
                "App Data watcher stopped",
                ["serial": .id(key.serial), "applicationId": .private(key.applicationID), "reason": .public(StopReason.noSubscriber)]
            )
        } else {
            watches[key] = watch
        }
    }
}

/// MMKV writes through a memory map, and the kernel reports no inotify event for a write made
/// that way (inotify(7): mmap, msync and munmap are not reported). Its files coming and going are
/// events; its values changing are not. The content of an MMKV source is read on this cadence
/// while somebody observes it: the `android_mmkv_mmap` poll exception.
public enum AndroidAppDataMMKV {
    public static let readInterval: Duration = .seconds(3)

    static func isMMKV(relativePath: String) -> Bool {
        relativePath.hasPrefix("files/mmkv/")
    }

    /// A signal every `readInterval` until the consumer stops.
    static func ticks(label applicationID: String) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let logger = TrailLogger(.android, "app-data.changes")
        logger.debug(
            "MMKV source read on a timer: a last-resort poll, inotify does not see writes through mmap",
            ["applicationId": .private(applicationID), "pollException": .public("android_mmkv_mmap"), "interval": .public(readInterval)]
        )
        let task = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: readInterval)
                } catch {
                    break
                }
                continuation.yield()
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}

package extension AndroidToolsBacking {
    /// The application's data folders watched on the device by `inotifyd` (see
    /// `AndroidAppDataInotify`): a write the app makes to its preferences or databases, and MMKV
    /// files coming or going, reach the observation without a read. The content of one MMKV
    /// source adds `AndroidAppDataMMKV.ticks` (no event for its writes). An app `run-as` refuses
    /// ends the stream; the observation then stays on its safety interval, as its reads fail the
    /// same way.
    func appDataChanges(
        applicationID: String,
        sourceID: String?,
        for context: ToolSessionContext
    ) async throws -> AsyncStream<Void> {
        try validate(context)
        let instance = try await requireInstance(for: context)
        guard let adbPath = adbExecutablePath else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "ADB is unavailable for Android App Data.",
                details: [.init(key: "capability", value: ToolCapabilityID.appData.rawValue)],
                causes: [.hostTransportUnavailable]
            )
        }
        let files = await AndroidAppDataChangeHub.shared.changes(
            for: .init(serial: instance.serial, bootIdentity: instance.bootIdentity, applicationID: applicationID),
            adbPath: adbPath
        )
        guard let sourceID else { return files }
        let source: AndroidAppDataSourceRegistry.Reference
        do {
            source = try await AndroidAppDataSourceRegistry.shared.resolve(
                sourceID,
                for: AndroidAppDataSourceScope(context: context, applicationID: applicationID)
            )
        } catch {
            // A token this Session did not issue: the content read refuses it the same way, so
            // the folder signal alone is enough.
            AndroidAppDataLog.reader.debug(
                "App Data signal for an unknown source; folder events only",
                ["applicationId": .private(applicationID), "error": .type(of: error)]
            )
            return files
        }
        guard AndroidAppDataMMKV.isMMKV(relativePath: source.relativePath) else { return files }
        return Self.mergedEndingWithFirst(files, AndroidAppDataMMKV.ticks(label: applicationID))
    }

    /// `primary` and `extra` as one signal that ends when `primary` ends (the folder set changed:
    /// the observation opens both again).
    static func mergedEndingWithFirst(_ primary: AsyncStream<Void>, _ extra: AsyncStream<Void>) -> AsyncStream<Void> {
        let (merged, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let relays = [
            Task {
                for await _ in primary { continuation.yield() }
                continuation.finish()
            },
            Task {
                for await _ in extra { continuation.yield() }
            },
        ]
        continuation.onTermination = { _ in relays.forEach { $0.cancel() } }
        return merged
    }
}
