import Foundation
import TrailClient

/// The diagnostics archive a user sends when Trail misbehaves: the same one `trail diagnostics
/// export` and `trail_diagnostics` write.
protocol DesktopDiagnosticsServicing: Sendable {
    func exportDiagnostics(to destination: URL, note: String?) async throws -> DiagnosticsExport
}

extension TrailDesktopService: DesktopDiagnosticsServicing {
    func exportDiagnostics(to destination: URL, note: String?) async throws -> DiagnosticsExport {
        try await client.exportDiagnostics(to: destination, note: note)
    }
}
