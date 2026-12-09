import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `toolsets` (global, state): which toolsets are enabled (`ToolsetsResponse` shape). Pushed by
    /// the store at each change from any surface; never read on a timer.
    static func toolsets(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "toolsets",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Components.Schemas.ToolsetsResponse>(values: {
                SignaledObservationSource(
                    name: "toolsets",
                    safetyInterval: nil,
                    debounce: .zero,
                    signals: { application.toolsets.changes() },
                    read: {
                        DaemonToolsetsWire.response(
                            await application.toolsets.settings(),
                            correlationID: "observation",
                            protocolVersion: .current
                        )
                    }
                ).values()
            })
        }
    }
}
