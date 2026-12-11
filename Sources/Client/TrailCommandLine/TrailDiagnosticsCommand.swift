import ArgumentParser
import TrailHost
import Foundation
import TrailClient
import TrailInstallation

struct DiagnosticsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "diagnostics",
        abstract: "Package what is needed to understand a problem with Trail on \(TrailHostWording.thisHost).",
        subcommands: [DiagnosticsExportCommand.self]
    )
}

struct DiagnosticsExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Write one .zip to send to whoever supports you.",
        discussion: """
            A release build's archive holds only Trail: its log files, the recent errors in them, \
            and typed facts (versions, states, ids, counts) about this Mac's toolchain (macOS, \
            Xcode, CoreSimulator, runtimes), the daemon, its devices and Trail's own crashes of \
            the last 7 days. No app name or id, project path, URL, device name, screen text or \
            tool output. A development build's archive holds everything: also the unified log's \
            Trail lines of the last hour, the raw tool output and the crash reports. It never \
            starts the daemon and never copies its token, device credentials or app data.
            """
    )

    @Option(
        name: .long,
        help: "A .zip file to write, or an existing folder to write a dated archive into (default: the current folder)."
    )
    var output: String?

    @Option(name: .long, help: "Your description of the problem, saved as description.txt in the archive.")
    var note: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let output = output
        let note = note
        let json = json
        try await runCommand(command: "diagnostics.export", json: json) { environment, printer in
            let destination = output.map {
                URL(fileURLWithPath: $0, relativeTo: environment.currentDirectory).standardizedFileURL
            } ?? environment.currentDirectory.standardizedFileURL
            let result = try await environment.exportDiagnostics(destination, note)
            try printer.success(
                command: "diagnostics.export",
                payload: result,
                json: json,
                human: diagnosticsLines(result).joined(separator: "\n")
            )
        }
    }
}

func diagnosticsLines(_ export: DiagnosticsExport) -> [String] {
    var lines = [export.path]
    for section in export.sections {
        let detail = section.detail.map { " (\($0))" } ?? ""
        lines.append("  \(section.name): \(section.status.rawValue)\(detail)")
    }
    return lines
}
