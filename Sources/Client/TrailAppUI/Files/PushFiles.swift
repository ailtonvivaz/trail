import Foundation

public enum PushFiles {
    public static func read(_ url: URL) throws -> PushField {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { file.closeFile() }
        let data = try file.read(upToCount: PushDraft.inputLimit + 1) ?? Data()
        guard data.count <= PushDraft.inputLimit else { throw PushPayloadError.tooLarge }
        guard let source = String(data: data, encoding: .utf8) else { throw PushPayloadError.invalid }
        return try PushField.read(source)
    }

    /// Keep only the file references in preferences. The file is also the document
    /// accepted by the command line and is read again whenever the person loads it.
    public static func savedKey(applicationID: String, android: Bool) -> String {
        "push.documents.\(android ? "android" : "ios").\(applicationID)"
    }

    public static func savedURLs(from data: Data) throws -> [URL] {
        if data.isEmpty { return [] }
        return try PropertyListDecoder().decode([URL].self, from: data).filter(\.isFileURL)
    }

    public static func remember(_ url: URL, in previous: [URL]) throws -> Data {
        try PropertyListEncoder().encode([url] + previous.filter { $0 != url })
    }
}
