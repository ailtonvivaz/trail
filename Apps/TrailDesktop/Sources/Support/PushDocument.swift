import Foundation
import SwiftUI
import TrailAppUI
import UniformTypeIdentifiers

struct PushDocument: FileDocument, Sendable {
    static var readableContentTypes: [UTType] {
        [.json] + [UTType(filenameExtension: "apns")].compactMap { $0 }
    }

    let contents: Data

    init(json: String) {
        contents = Data(json.utf8)
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw PushPayloadError.invalid }
        contents = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: contents)
    }
}
