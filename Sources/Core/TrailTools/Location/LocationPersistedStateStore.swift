import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

private let persistedStateLogger = TrailLogger(.tools, "location")

/// The last location Trail applied to a device that cannot be read back (iOS Simulator, iPhone),
/// kept on disk so a daemon restart still knows what the device shows. One JSON file keyed by
/// device id, written atomically; a missing or unreadable file means "nothing persisted".
/// `LocationAppliedStateStore` clears an entry on `clear` and when the device restarts, is erased
/// or (iPhone) its Session ends, so a stale point is never reported.
package final class LocationPersistedStateStore: Sendable {
    package struct Entry: Codable, Hashable, Sendable {
        package let coordinates: LocationCoordinates
        package let place: LocationPlace?
        package let appliedAt: Date
        /// The boot of the device the point was applied on (`DeviceSessionAccess.bootIdentity`):
        /// a restart or an erase gives another one, so the point is no longer what the device shows.
        package let bootIdentity: String

        package init(
            coordinates: LocationCoordinates,
            place: LocationPlace?,
            appliedAt: Date,
            bootIdentity: String
        ) {
            self.coordinates = coordinates
            self.place = place
            self.appliedAt = appliedAt
            self.bootIdentity = bootIdentity
        }
    }

    private struct Envelope: Codable {
        let schemaVersion: Int
        let devices: [String: Entry]
    }

    private static let schemaVersion = 2

    private let fileURL: URL
    private let entries: Mutex<[String: Entry]?>

    package init(fileURL: URL) {
        self.fileURL = fileURL
        entries = Mutex(nil)
    }

    /// Only the namespaces whose provider cannot read the device location persist.
    package static func persists(_ deviceID: DeviceID) -> Bool {
        switch deviceID.namespace {
        case .iOSSimulator, .iOSDevice: true
        case .androidEmulator, .androidDevice: false
        }
    }

    package func entry(for deviceID: DeviceID) -> Entry? {
        guard Self.persists(deviceID) else { return nil }
        return entries.withLock { loaded in
            loadIfNeeded(&loaded)[deviceID.rawValue]
        }
    }

    package func save(_ entry: Entry, for deviceID: DeviceID) {
        guard Self.persists(deviceID) else { return }
        entries.withLock { loaded in
            var devices = loadIfNeeded(&loaded)
            devices[deviceID.rawValue] = entry
            write(devices, into: &loaded)
        }
    }

    package func remove(deviceID: DeviceID) {
        guard Self.persists(deviceID) else { return }
        entries.withLock { loaded in
            var devices = loadIfNeeded(&loaded)
            guard devices.removeValue(forKey: deviceID.rawValue) != nil else { return }
            write(devices, into: &loaded)
        }
    }

    private func loadIfNeeded(_ loaded: inout [String: Entry]?) -> [String: Entry] {
        if let loaded { return loaded }
        let devices = readFile()
        loaded = devices
        return devices
    }

    private func readFile() -> [String: Entry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let envelope = try decoder.decode(Envelope.self, from: data)
            guard envelope.schemaVersion == Self.schemaVersion else {
                persistedStateLogger.debug("Persisted location state has another schema; ignoring it")
                return [:]
            }
            return envelope.devices
        } catch {
            persistedStateLogger.debug("Persisted location state unreadable; ignoring it cause=\(error: error)")
            return [:]
        }
    }

    private func write(_ devices: [String: Entry], into loaded: inout [String: Entry]?) {
        loaded = devices
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            let data = try encoder.encode(Envelope(schemaVersion: Self.schemaVersion, devices: devices))
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            persistedStateLogger.debug("Persisted location state not written cause=\(error: error)")
        }
    }
}
