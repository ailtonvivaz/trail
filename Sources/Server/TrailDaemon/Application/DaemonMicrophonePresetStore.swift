import Crypto
import Foundation
import TrailRuntime
import TrailTools

/// The daemon serializes read-modify-write per library. Each file belongs to one application;
/// paths and speech text stay in the user's private data directory.
actor DaemonMicrophonePresetStore {
    struct Preset: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let selection: MicrophoneSelection

        func validated() throws -> Self {
            try DaemonMicrophonePresetStore.validateID(id)
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 128,
                  trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw TrailError(code: .invalidArgument, message: "Enter a preset name of up to 128 UTF-8 bytes.")
            }
            return try Self(id: id, name: trimmed, selection: selection.validatedForPreset())
        }
    }

    struct Library: Codable, Equatable, Sendable {
        let applicationID: String
        var presets: [Preset]
    }

    private static let maximumPresets = 100
    // Save returns the full library. Leave room for the MCP result envelope.
    private static let maximumBytes = 240 * 1_024
    private let directory: URL
    private let signal = ChangeSignal<String>()

    nonisolated func changes(applicationID: String) -> AsyncStream<Void> {
        signal.changes(for: applicationID)
    }

    init(dataDirectory: URL) {
        directory = dataDirectory.appendingPathComponent("microphone-presets", isDirectory: true)
    }

    func list(applicationID: String) throws -> Library {
        try MicrophoneSelection.validateApplicationID(applicationID)
        let url = documentURL(applicationID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Library(applicationID: applicationID, presets: [])
        }
        do {
            let bytes = try DaemonSecureFile.readUserOnly(url, maximumByteCount: Self.maximumBytes)
            let library = try JSONDecoder().decode(Library.self, from: bytes)
            guard library.applicationID == applicationID, library.presets.count <= Self.maximumPresets,
                  Set(library.presets.map(\.id)).count == library.presets.count else {
                throw Self.unreadable
            }
            for preset in library.presets {
                guard preset.selection.applicationID == applicationID, try preset.validated() == preset else {
                    throw Self.unreadable
                }
            }
            return library
        } catch {
            Self.logger.debug("Could not read microphone presets", ["error.type": .type(of: error)])
            throw Self.unreadable
        }
    }

    func save(id: String, name: String, selection: MicrophoneSelection) throws -> Library {
        let preset = try Preset(
            id: id.isEmpty ? UUID().uuidString.lowercased() : id, name: name, selection: selection
        ).validated()
        guard let applicationID = preset.selection.applicationID else {
            throw TrailError(code: .invalidArgument, message: "Choose an app for this microphone preset.")
        }
        var library = try list(applicationID: applicationID)
        if !id.isEmpty {
            guard let index = library.presets.firstIndex(where: { $0.id == id }) else {
                throw TrailError(code: .targetNotFound, message: "This app has no microphone preset with that ID.")
            }
            library.presets.remove(at: index)
        }
        guard library.presets.count < Self.maximumPresets else {
            throw TrailError(code: .invalidArgument, message: "An app can have up to 100 microphone presets.")
        }
        library.presets.insert(preset, at: 0)
        return try persist(library)
    }

    func delete(applicationID: String, id: String) throws -> Library {
        try Self.validateID(id)
        var library = try list(applicationID: applicationID)
        guard let index = library.presets.firstIndex(where: { $0.id == id }) else { return library }
        library.presets.remove(at: index)
        return try persist(library)
    }

    private func persist(_ library: Library) throws -> Library {
        let bytes = try JSONEncoder().encode(library)
        guard bytes.count <= Self.maximumBytes else {
            throw TrailError(code: .invalidArgument, message: "Microphone presets for one app can use up to 240 KB.")
        }
        do {
            try DaemonSecureFile.writeAtomically(bytes, to: documentURL(library.applicationID))
        } catch {
            Self.logger.debug("Could not write microphone presets", ["error.type": .type(of: error)])
            throw TrailError(code: .hostTransportUnavailable, message: "Could not save microphone presets.")
        }
        signal.notify(library.applicationID)
        return library
    }

    private func documentURL(_ applicationID: String) -> URL {
        let digest = SHA256.hash(data: Data(applicationID.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("v1-\(digest).json")
    }

    private static func validateID(_ id: String) throws {
        guard !id.isEmpty, id.utf8.count <= 128, id.unicodeScalars.allSatisfy({
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-")
        }) else {
            throw TrailError(code: .invalidArgument, message: "Enter a valid microphone preset ID.")
        }
    }

    private static let logger = TrailLogger(.daemon, "microphone-presets")
    private static let unreadable = TrailError(
        code: .hostTransportUnavailable, message: "Could not read the saved microphone presets for this app."
    )
}
