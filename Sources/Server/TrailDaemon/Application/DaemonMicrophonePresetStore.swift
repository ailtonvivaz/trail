import Crypto
import Foundation
import TrailRuntime
import TrailTools

/// The daemon serializes read-modify-write per library. Each file belongs to one application;
/// paths and speech text stay in the user's private data directory.
///
/// A library holds the app's pinned presets, kept until deleted, and the sources the app heard most
/// recently (unpinned), recorded on their own and named after their text or file; only the newest
/// `maximumRecent` of those stay.
actor DaemonMicrophonePresetStore {
    struct Preset: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let selection: MicrophoneSelection
        var pinned: Bool
        /// When the app last heard it, in seconds since the Unix epoch.
        var usedAt: Double?

        init(id: String, name: String, selection: MicrophoneSelection, pinned: Bool = true, usedAt: Double? = nil) {
            self.id = id
            self.name = name
            self.selection = selection
            self.pinned = pinned
            self.usedAt = usedAt
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            selection = try container.decode(MicrophoneSelection.self, forKey: .selection)
            // Presets saved before recents were all kept for good.
            pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? true
            usedAt = try container.decodeIfPresent(Double.self, forKey: .usedAt)
        }

        func validated() throws -> Self {
            try DaemonMicrophonePresetStore.validateID(id)
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 128,
                  trimmed.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw TrailError(code: .invalidArgument, message: "Enter a preset name of up to 128 UTF-8 bytes.")
            }
            return try Self(id: id, name: trimmed, selection: selection.validatedForPreset(), pinned: pinned, usedAt: usedAt)
        }
    }

    struct Library: Codable, Equatable, Sendable {
        let applicationID: String
        var presets: [Preset]
    }

    private static let maximumPresets = 100
    static let maximumRecent = 5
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

    /// Creates (empty `id`) or replaces a preset: a new name, new audio, or pinned on or off.
    func save(id: String, name: String, selection: MicrophoneSelection, pinned: Bool = true) throws -> Library {
        var preset = try Preset(
            id: id.isEmpty ? UUID().uuidString.lowercased() : id, name: name, selection: selection, pinned: pinned
        ).validated()
        guard let applicationID = preset.selection.applicationID else {
            throw TrailError(code: .invalidArgument, message: "Choose an app for this microphone preset.")
        }
        var library = try list(applicationID: applicationID)
        if !id.isEmpty {
            guard let index = library.presets.firstIndex(where: { $0.id == id }) else {
                throw TrailError(code: .targetNotFound, message: "This app has no microphone preset with that ID.")
            }
            preset.usedAt = library.presets[index].usedAt
            library.presets.remove(at: index)
        } else if let index = library.presets.firstIndex(where: { !$0.pinned && $0.selection.sameAudio(as: preset.selection) }) {
            // Saving audio the app heard recently keeps it once, as the saved one.
            preset.usedAt = library.presets[index].usedAt
            library.presets.remove(at: index)
        }
        guard library.presets.count < Self.maximumPresets else {
            throw TrailError(code: .invalidArgument, message: "An app can have up to 100 microphone presets.")
        }
        library.presets.insert(preset, at: 0)
        Self.trimRecent(&library)
        return try persist(library)
    }

    /// The app heard `selection` (speech or a file) at `time`: it moves to the front, or joins the
    /// recent ones named after its text or file.
    func recordUse(_ selection: MicrophoneSelection, at time: Double) throws {
        guard let applicationID = selection.applicationID,
              selection.source == "speech" || selection.source == "file" else { return }
        var library = try list(applicationID: applicationID)
        let entry: Preset
        if let index = library.presets.firstIndex(where: { $0.selection.sameAudio(as: selection) }) {
            var existing = library.presets.remove(at: index)
            existing.usedAt = time
            entry = existing
        } else {
            let heard = MicrophoneSelection(
                source: selection.source, applicationID: applicationID, path: selection.path, loop: selection.loop,
                text: selection.text, voice: selection.voice, language: selection.language
            )
            entry = try Preset(
                id: UUID().uuidString.lowercased(), name: Self.name(for: heard), selection: heard, pinned: false, usedAt: time
            ).validated()
        }
        library.presets.insert(entry, at: 0)
        Self.trimRecent(&library)
        guard library.presets.count <= Self.maximumPresets else { return }
        _ = try persist(library)
    }

    /// The first line of the text or the file's name, within a preset name's limit.
    static func name(for selection: MicrophoneSelection) -> String {
        let full = selection.source == "file"
            ? selection.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
            : (selection.text ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var name = full.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.unicodeScalars.contains { $0.properties.generalCategory == .control } }
        while name.utf8.count > 128 { name.removeLast() }
        return name.isEmpty ? "Audio" : name
    }

    /// Keeps the newest `maximumRecent` unpinned presets.
    private static func trimRecent(_ library: inout Library) {
        let recent = library.presets.filter { !$0.pinned }.sorted { ($0.usedAt ?? 0) > ($1.usedAt ?? 0) }
        let dropped = Set(recent.dropFirst(maximumRecent).map(\.id))
        library.presets.removeAll { dropped.contains($0.id) }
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
