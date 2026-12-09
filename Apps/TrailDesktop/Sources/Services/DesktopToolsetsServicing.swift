import Foundation
import TrailClient

/// Which groups of tools the agents get (`toolsets`, topic `toolsets`): one document in the
/// daemon, the same the CLI (`trail integrations toolsets`) and the MCP (`set_toolsets`) change.
protocol DesktopToolsetsServicing: Sendable {
    func observeToolsets() async -> AsyncThrowingStream<DesktopObserved<TrailToolsetSettings>, any Error>
    /// Replaces the whole enabled set and returns the settings after it.
    func changeToolsets(_ enabled: Set<TrailToolset>) async throws -> TrailToolsetSettings
}

extension TrailDesktopService: DesktopToolsetsServicing {
    func observeToolsets() async -> AsyncThrowingStream<DesktopObserved<TrailToolsetSettings>, any Error> {
        Self.desktopObservation(client.observe(.toolsets), topic: "toolsets") { $0 }
    }

    func changeToolsets(_ enabled: Set<TrailToolset>) async throws -> TrailToolsetSettings {
        try await client.setToolsets(enabled)
    }
}
