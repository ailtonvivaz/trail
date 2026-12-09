import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct ScreenshotDocument: FileDocument, Hashable, Sendable {
    static var readableContentTypes: [UTType] { [.png] }

    let png: Data

    init(png: Data) {
        self.png = png
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw ScreenshotDocumentError.missingFileContents
        }
        png = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: png)
    }

    static func suggestedFilename(
        deviceName: String,
        capturedAt: Date = Date()
    ) -> String {
        let component = sanitizedFilenameComponent(deviceName)
        let timestamp = utcTimestamp(capturedAt)
        return (["Trail", component, timestamp].compactMap { $0 })
            .joined(separator: "-") + ".png"
    }
}

enum ScreenshotDocumentError: Error, Sendable {
    case missingFileContents

    var localizationKey: LocalizedStringResource {
        "screenshot.error.invalid_document"
    }

    var technicalCode: String {
        "screenshot_document_missing_file_contents"
    }
}

struct ScreenshotExportRequest: Identifiable, Hashable, Sendable {
    let revision: UInt64
    let document: ScreenshotDocument
    let suggestedFilename: String

    var id: UInt64 { revision }
}

struct ScreenshotExportRequestSequence: Sendable {
    private(set) var revision: UInt64 = 0

    mutating func next(
        png: Data,
        deviceName: String,
        capturedAt: Date = Date()
    ) -> ScreenshotExportRequest {
        revision += 1
        return ScreenshotExportRequest(
            revision: revision,
            document: ScreenshotDocument(png: png),
            suggestedFilename: ScreenshotDocument.suggestedFilename(
                deviceName: deviceName,
                capturedAt: capturedAt
            )
        )
    }
}

private extension ScreenshotDocument {
    static func sanitizedFilenameComponent(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var result = ""
        var needsSeparator = false
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                if needsSeparator, !result.isEmpty {
                    result.append("-")
                }
                result.unicodeScalars.append(scalar)
                needsSeparator = false
            } else {
                needsSeparator = true
            }

            if result.unicodeScalars.count >= 80 {
                break
            }
        }

        return result.isEmpty ? nil : result
    }

    static func utcTimestamp(_ date: Date) -> String {
        let timeZone = TimeZone(secondsFromGMT: 0)!
        let components = Calendar(identifier: .gregorian).dateComponents(
            in: timeZone,
            from: date
        )
        return String(
            format: "%04d-%02d-%02d-%02d%02d%02dZ",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0,
            components.second ?? 0
        )
    }
}
