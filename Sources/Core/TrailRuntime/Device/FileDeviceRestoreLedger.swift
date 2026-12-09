import Crypto
import Foundation
import Synchronization

/// The restore ledger on disk: one JSON file per device under `directory`, named by a hash
/// of the device ID, so what Trail changed on a device survives a crashed or restarted daemon and
/// is undone the next time a Session opens on that device.
///
/// The entries can hold device data (the clipboard text before Trail wrote to it), so the file is
/// local to this Mac and readable only by the user: 0600 in a 0700 directory, written atomically.
/// The content never goes to a log.
public final class FileDeviceRestoreLedger: DeviceRestoreLedger {
    private let directory: URL
    private let lock = Mutex(())

    public init(directory: URL) {
        self.directory = directory
    }

    public func record(_ entry: DeviceRestoreEntry, for deviceID: DeviceID) throws {
        try lock.withLock { _ in
            var entries = try readEntries(for: deviceID)
            guard !entries.contains(where: { $0.key == entry.key }) else { return }
            entries.append(entry)
            try write(entries, for: deviceID)
        }
    }

    public func entries(for deviceID: DeviceID) throws -> [DeviceRestoreEntry] {
        try lock.withLock { _ in try readEntries(for: deviceID) }
    }

    public func remove(_ key: DeviceRestoreKey, for deviceID: DeviceID) throws {
        try lock.withLock { _ in
            let entries = try readEntries(for: deviceID)
            let kept = entries.filter { $0.key != key }
            guard kept.count != entries.count else { return }
            if kept.isEmpty {
                try FileManager.default.removeItem(at: fileURL(for: deviceID))
            } else {
                try write(kept, for: deviceID)
            }
        }
    }

    /// A missing file is an empty ledger. Any other read error throws: treating it as empty would let
    /// the next `record` overwrite restorations that are still pending, so the callers fail instead
    /// (`record` and `remove` refuse to write; the restore coordinator logs and leaves the file
    /// alone for the next moment).
    ///
    /// A file that reads but does not decode can never be understood again, and refusing forever
    /// would stop Trail from recording any later change on this device. It is therefore moved
    /// aside to `<name>.corrupt-<milliseconds>` (never deleted, so the bytes stay for diagnosis or
    /// manual recovery) and the ledger starts empty. If the move itself fails, that throws too.
    private func readEntries(for deviceID: DeviceID) throws -> [DeviceRestoreEntry] {
        let url = fileURL(for: deviceID)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        } catch {
            RuntimeLog.debug(
                category: "device-restore",
                "ledger_read_failed device=\(deviceID, privacy: .public) error=\(error: error)"
            )
            throw error
        }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            return try decoder.decode([DeviceRestoreEntry].self, from: data)
        } catch {
            let quarantine = url.appendingPathExtension(
                "corrupt-\(Int64(Date().timeIntervalSince1970 * 1000))"
            )
            RuntimeLog.debug(
                category: "device-restore",
                "ledger_corrupt device=\(deviceID, privacy: .public) quarantine=\(quarantine.lastPathComponent, privacy: .private) error=\(error: error)"
            )
            try FileManager.default.moveItem(at: url, to: quarantine)
            return []
        }
    }

    private func write(_ entries: [DeviceRestoreEntry], for deviceID: DeviceID) throws {
        let manager = FileManager.default
        try manager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let url = fileURL(for: deviceID)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(entries)
        try data.write(to: url, options: [.atomic])
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func fileURL(for deviceID: DeviceID) -> URL {
        let digest = SHA256.hash(data: Data(deviceID.rawValue.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory.appendingPathComponent("\(digest).json", isDirectory: false)
    }
}
