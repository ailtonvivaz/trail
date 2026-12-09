import Foundation
import TrailInstallation
import TrailRuntime

/// The iPhones every Trail on this Mac has seen: `~/Library/Application Support/Trail-shared/ios-devices.json`
/// (`TrailSharedIOSDeviceListFile`). UDIDs and when each was last seen, nothing secret: the pair record
/// is still read from usbmuxd.
///
/// Why it exists (B31): over Wi-Fi an advert carries no UDID, so discovery can only match it against
/// candidate UDIDs. A fresh data folder knows none, but another Trail of the same user does.
///
/// An actor, each write atomic. A read-modify-write across two daemons can lose an entry written in
/// the same instant; the next sighting writes it again. A file Trail cannot read is reported at debug
/// and treated as empty. With `fileURL == nil` (an isolated `TRAIL_HOME` daemon) it reads and writes nothing.
actor SharedIOSDeviceList {
    struct Entry: Codable, Equatable, Sendable {
        let udid: String
        let lastSeenMilliseconds: Int64
    }

    private struct Document: Codable {
        let devices: [Entry]
    }

    /// The list of this process: one actor per process, so the known-device store and discovery never
    /// read-modify-write the file against each other. `nil` path with `TRAIL_HOME` set.
    static let current = SharedIOSDeviceList(fileURL: TrailSharedIOSDeviceListFile.resolve())

    private let fileURL: URL?
    private let logger: TrailLogger

    init(fileURL: URL?, logger: TrailLogger = TrailLogger(.daemon, "shared-ios-devices")) {
        self.fileURL = fileURL
        self.logger = logger
    }

    var url: URL? { fileURL }

    func entries() -> [Entry] {
        guard let fileURL else { return [] }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        do {
            return try JSONDecoder().decode(Document.self, from: Data(contentsOf: fileURL)).devices
        } catch {
            logger.debug(
                "Shared iPhone list could not be read; treating it as empty",
                ["path": .private(fileURL.path), "reason": .error(error)]
            )
            return []
        }
    }

    func udids() -> [String] {
        entries().map(\.udid)
    }

    /// An iPhone no Trail on this Mac saw for this long leaves the list (sold, unpaired): the list does not only grow.
    static let maximumAge: Duration = .seconds(180 * 24 * 60 * 60)

    /// Adds the sightings, keeping the newest `lastSeen` per UDID, and drops entries older than `maximumAge`;
    /// writes only when the file changes.
    func record(_ sightings: [Entry]) {
        guard let fileURL, !sightings.isEmpty else { return }
        var byUDID = Dictionary(entries().map { ($0.udid, $0) }, uniquingKeysWith: { first, second in
            first.lastSeenMilliseconds >= second.lastSeenMilliseconds ? first : second
        })
        let before = byUDID
        for sighting in sightings where !sighting.udid.isEmpty {
            if let existing = byUDID[sighting.udid], existing.lastSeenMilliseconds >= sighting.lastSeenMilliseconds {
                continue
            }
            byUDID[sighting.udid] = sighting
        }
        let newest = byUDID.values.map(\.lastSeenMilliseconds).max() ?? 0
        let maximumAgeMilliseconds = Self.maximumAge.components.seconds * 1000
        byUDID = byUDID.filter { newest - $0.value.lastSeenMilliseconds <= maximumAgeMilliseconds }
        guard byUDID != before else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let document = Document(devices: byUDID.values.sorted { $0.udid < $1.udid })
            try DaemonSecureFile.writeAtomically(encoder.encode(document), to: fileURL)
        } catch {
            logger.debug(
                "Shared iPhone list could not be written",
                ["path": .private(fileURL.path), "reason": .error(error)]
            )
        }
    }
}

/// The folder's known-device store, plus a copy of each iPhone's UDID into the Mac-wide list: what this
/// Trail remembers (read at start, written whenever the known set changes) becomes a candidate for
/// every other Trail's discovery.
struct SharedListRecordingKnownDeviceStore: KnownDeviceStore {
    let base: any KnownDeviceStore
    let shared: SharedIOSDeviceList

    func load() async -> [KnownDevice] {
        let devices = await base.load()
        await shared.record(Self.sightings(devices))
        return devices
    }

    func save(_ devices: [KnownDevice]) async throws {
        try await base.save(devices)
        await shared.record(Self.sightings(devices))
    }

    static func sightings(_ devices: [KnownDevice]) -> [SharedIOSDeviceList.Entry] {
        devices
            .filter { $0.deviceID.namespace == .iOSDevice }
            .map { .init(udid: $0.deviceID.nativeIdentifier, lastSeenMilliseconds: $0.lastSeenMilliseconds) }
    }
}
