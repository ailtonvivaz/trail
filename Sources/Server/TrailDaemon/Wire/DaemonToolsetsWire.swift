import Foundation
import TrailRuntime
import TrailAPITypes

/// Wire shape of `ToolsetSettings` (`/v0/toolsets`, topic `toolsets`).
enum DaemonToolsetsWire {
    static func response(
        _ settings: ToolsetSettings,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) -> Components.Schemas.ToolsetsResponse {
        .init(
            enabled: settings.orderedIDs,
            metadata: DaemonWireMapper.metadata(
                correlationID: correlationID,
                protocolVersion: protocolVersion
            )
        )
    }
}
