import AppKit
import Foundation
import Observation
import TrailClient
import TrailLogging
import UniformTypeIdentifiers

/// Help › Export Diagnostics…: says what the archive holds and never holds, takes an optional
/// description of the problem, asks where to save it, writes it and shows it in the Finder, ready
/// to attach to a message.
@MainActor
@Observable
final class DesktopDiagnosticsExporter {
    private let service: (any DesktopDiagnosticsServicing)?
    /// One export at a time: the menu item is off while one runs.
    private(set) var isExporting = false

    var isAvailable: Bool { service != nil && !isExporting }

    init(service: (any DesktopDiagnosticsServicing)?) {
        self.service = service
    }

    func export() {
        guard let service, !isExporting else { return }
        guard let note = askForNote() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = TrailClient.diagnosticsArchiveName()
        panel.title = String(localized: "diagnostics.export.title")
        panel.prompt = String(localized: "diagnostics.export.prompt")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isExporting = true
        Task {
            defer { isExporting = false }
            do {
                try await Self.export(with: service, to: url, note: note)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                // The error repeats the folder the user chose: private.
                DesktopLog.application.error(
                    "Diagnostics export failed",
                    ["error.type": .type(of: error), "error": .private(error)]
                )
                let alert = NSAlert()
                alert.messageText = String(localized: "error.title")
                alert.informativeText = String(localized: "diagnostics.export.failed")
                alert.runModal()
            }
        }
    }

    /// What goes in the archive and what never does, with a field for the user's own words.
    /// `nil` when the user cancels; an empty note when they write nothing.
    private func askForNote() -> String? {
        let alert = NSAlert()
        alert.messageText = String(localized: "diagnostics.export.title")
        // A development build scrubs nothing; saying otherwise would be a promise it does not keep.
        alert.informativeText = TrailLog.revealsPrivateValues
            ? String(localized: "diagnostics.export.notice_development")
            : String(localized: "diagnostics.export.notice")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 72))
        field.placeholderString = String(localized: "diagnostics.export.note_placeholder")
        field.usesSingleLineMode = false
        field.lineBreakMode = .byWordWrapping
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "diagnostics.export.continue"))
        alert.addButton(withTitle: String(localized: "action.cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    /// Writes beside the destination first and replaces the chosen file only once the archive
    /// exists: a failed export leaves the file the user picked as it was. (The panel already asked
    /// whether to replace it; the export itself never replaces a file.)
    private static func export(
        with service: any DesktopDiagnosticsServicing,
        to url: URL,
        note: String
    ) async throws {
        let scratch = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: url,
            create: true
        )
        defer {
            do {
                try FileManager.default.removeItem(at: scratch)
            } catch {
                DesktopLog.application.debug(
                    "Diagnostics scratch folder left behind",
                    ["error.type": .type(of: error)]
                )
            }
        }
        let staged = scratch.appendingPathComponent(url.lastPathComponent)
        _ = try await service.exportDiagnostics(to: staged, note: note)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: url)
        }
    }
}
