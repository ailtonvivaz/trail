import AppKit
import Foundation
import TrailLogging
import UniformTypeIdentifiers

enum DesktopLogExport {
    static func contents(recordsNewestFirst: [DesktopLogRecord]) -> String {
        let contents = recordsNewestFirst
            .reversed()
            .map(\.entry.raw)
            .joined(separator: "\n")
        return contents.isEmpty ? "" : "\(contents)\n"
    }

    static func suggestedFilename(at date: Date = .now) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: date)
        return "trail-logs-\(timestamp.replacingOccurrences(of: ":", with: "-")).log"
    }
}

@MainActor
enum DesktopLogExporter {
    static func save(
        recordsNewestFirst: [DesktopLogRecord],
        title: LocalizedStringResource,
        prompt: LocalizedStringResource,
        errorTitle: LocalizedStringResource,
        errorMessage: LocalizedStringResource
    ) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "log") ?? .plainText]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = DesktopLogExport.suggestedFilename()
        panel.title = String(localized: title)
        panel.prompt = String(localized: prompt)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try DesktopLogExport.contents(recordsNewestFirst: recordsNewestFirst)
                .write(to: url, atomically: true, encoding: .utf8)
        } catch {
            DesktopLog.runtime.error(
                "Log export failed error=\(error: error)"
            )
            let alert = NSAlert()
            alert.messageText = String(localized: errorTitle)
            alert.informativeText = String(localized: errorMessage)
            alert.runModal()
        }
    }
}
