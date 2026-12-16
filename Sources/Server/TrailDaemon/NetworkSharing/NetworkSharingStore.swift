import Foundation
import TrailRuntime

/// A physical device added to network sharing.
struct NetworkSharingDevice: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case iphone, ipad, android, other

        /// iPadOS browsers call themselves a Mac.
        init(userAgent: String) {
            self = if userAgent.contains("iPhone") { .iphone }
                else if userAgent.contains("iPad") || userAgent.contains("Macintosh") { .ipad }
                else if userAgent.contains("Android") { .android }
                else { .other }
        }
    }

    let id: String
    /// The secret part of its address. Only its own setup page shows it.
    let code: String
    var name: String?
    let kind: Kind
    /// When it last read a QR code.
    var addedAt: Date
    /// This Mac's name or address, and port, in its Wi-Fi settings.
    var host: String
    var port: Int
    /// Where it last fetched its automatic proxy file from: the proxy takes connections from there only. Before
    /// its first fetch (`lastUsedAt` is nil), where it was added from.
    var ipAddress: String?
    var lastUsedAt: Date?
}

/// `settings.json` of network sharing, readable only by its owner (it holds the devices' secrets).
struct NetworkSharingSettings: Codable, Equatable, Sendable {
    var enabled = false
    var port: Int
    var domains: [String] = []
    var devices: [NetworkSharingDevice] = []
}

struct NetworkSharingStore: Sendable {
    let directory: URL

    private var fileURL: URL { directory.appendingPathComponent("settings.json", isDirectory: false) }

    func load() throws -> NetworkSharingSettings? {
        try DaemonSecureFile.prepareDirectory(directory)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try DaemonSecureFile.readUserOnly(fileURL, maximumByteCount: 1024 * 1024)
        return try JSONDecoder().decode(NetworkSharingSettings.self, from: data)
    }

    func save(_ settings: NetworkSharingSettings) throws {
        try DaemonSecureFile.prepareDirectory(directory)
        try DaemonSecureFile.writeAtomically(JSONEncoder().encode(settings), to: fileURL)
    }
}
