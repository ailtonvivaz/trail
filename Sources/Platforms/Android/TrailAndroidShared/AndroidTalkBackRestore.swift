import Foundation
import TrailRuntime

/// What Trail changed to turn TalkBack on for one device, kept on disk until Trail turns it off
/// again. `owner` is the daemon process that turned it on: a record of another process is
/// a daemon that died with TalkBack on, restored on the next acquisition.
package struct AndroidTalkBackRestoreRecord: Codable, Sendable, Hashable {
    package let settings: AndroidTalkBackSettings
    package let owner: String

    package init(settings: AndroidTalkBackSettings, owner: String = AndroidTalkBackRestoreFiles.processOwner) {
        self.settings = settings
        self.owner = owner
    }
}

/// One JSON file per device under `<data home>/screen-reader/`.
package struct AndroidTalkBackRestoreFiles: Sendable {
    /// This daemon process. The adapter and the Tool provider share it.
    package static let processOwner = UUID().uuidString.lowercased()

    package let directory: URL

    package init(dataDirectory: URL) {
        directory = dataDirectory.appendingPathComponent("screen-reader", isDirectory: true)
    }

    package func load(_ deviceID: DeviceID) throws -> AndroidTalkBackRestoreRecord? {
        let url = file(for: deviceID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(AndroidTalkBackRestoreRecord.self, from: Data(contentsOf: url))
    }

    package func save(_ record: AndroidTalkBackRestoreRecord, for deviceID: DeviceID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: file(for: deviceID), options: .atomic)
    }

    package func remove(_ deviceID: DeviceID) throws {
        let url = file(for: deviceID)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func file(for deviceID: DeviceID) -> URL {
        let safe = deviceID.rawValue.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        return directory.appendingPathComponent("talkback-\(String(safe)).json")
    }
}

/// When a Session's connection puts TalkBack back.
package enum AndroidTalkBackRestoreMoment: Sendable {
    /// A new Session: only a record a dead daemon left.
    case acquisition
    /// The daemon stops: only this process's record.
    case runtimeShutdown

    package func applies(to record: AndroidTalkBackRestoreRecord) -> Bool {
        switch self {
        case .acquisition: record.owner != AndroidTalkBackRestoreFiles.processOwner
        case .runtimeShutdown: record.owner == AndroidTalkBackRestoreFiles.processOwner
        }
    }
}

extension AndroidScreenReaderConnection {
    /// Writes back the settings a record kept and drops the record, when `moment` covers it.
    /// Best effort: a failure is logged and the record stays for the next chance. Returns whether
    /// it restored.
    @discardableResult
    package func restoreTalkBack(
        _ moment: AndroidTalkBackRestoreMoment,
        deviceID: DeviceID,
        files: AndroidTalkBackRestoreFiles
    ) async -> Bool {
        do {
            guard let record = try files.load(deviceID), moment.applies(to: record) else { return false }
            try await applyTalkBackSettings(record.settings)
            try files.remove(deviceID)
            AndroidLog.screenReader.debug(
                "TalkBack restored device=\(deviceID, privacy: .id) moment=\(String(describing: moment), privacy: .private)"
            )
            return true
        } catch {
            AndroidLog.screenReader.debug(
                "TalkBack restore failed device=\(deviceID, privacy: .id) moment=\(String(describing: moment), privacy: .private) error=\(error: error)"
            )
            return false
        }
    }
}

