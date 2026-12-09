import Foundation
import TrailAndroidShared

/// A process as the system knows it: a PID alone is reused, PID plus start time is not.
package struct AndroidProcessIdentity: Codable, Sendable, Hashable {
    package let pid: Int32
    package let startedAt: Date

    package init(pid: Int32, startedAt: Date) {
        self.pid = pid
        self.startedAt = startedAt
    }
}

/// What Trail wrote when one of its daemons started the adb server (`start-server`): which server
/// process listened on 5037 afterwards and which daemon started it. macOS grants Local Network to
/// the app responsible for the process that started the server, so the starter decides whether
/// Trail may restart it.
package struct AndroidADBServerRecord: Codable, Sendable, Equatable {
    package let serverPID: Int32
    package let starter: AndroidProcessIdentity

    package init(serverPID: Int32, starter: AndroidProcessIdentity) {
        self.serverPID = serverPID
        self.starter = starter
    }
}

/// Who started the adb server that listens now.
package enum AndroidADBServerStarter: String, Sendable, Equatable {
    /// This daemon.
    case thisTrail = "this_trail"
    /// A Trail daemon that has quit (the app relaunched or updated): Trail restarts it by itself.
    case trailGone = "trail_gone"
    /// Another Trail daemon that still runs: left alone.
    case otherTrail = "other_trail"
    /// No Trail record matches: Android Studio, a terminal, React Native, Flutter. Only with consent.
    case otherProgram = "other_program"

    /// - Parameter isAlive: whether exactly that process (PID and start time) still runs.
    package static func classify(
        record: AndroidADBServerRecord?,
        listeningPID: Int32?,
        me: AndroidProcessIdentity,
        isAlive: (AndroidProcessIdentity) -> Bool
    ) -> AndroidADBServerStarter {
        guard let record, let listeningPID, record.serverPID == listeningPID else { return .otherProgram }
        if record.starter == me { return .thisTrail }
        return isAlive(record.starter) ? .otherTrail : .trailGone
    }
}

/// The record file, shared by every Trail daemon on this Mac (the adb server is one per Mac).
package struct AndroidADBServerRecordStore: Sendable {
    package let file: URL

    package init(file: URL) {
        self.file = file
    }

    /// Nil when there is no record or it cannot be read (a missing record is the common case).
    package func read() -> AndroidADBServerRecord? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            return try JSONDecoder().decode(AndroidADBServerRecord.self, from: Data(contentsOf: file))
        } catch {
            AndroidLog.device.debug("adb server record unreadable error=\(error: error)")
            return nil
        }
    }

    package func write(_ record: AndroidADBServerRecord) throws {
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
    }
}
