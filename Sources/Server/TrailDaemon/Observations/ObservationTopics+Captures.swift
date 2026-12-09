import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `captures` (global, state): the Capture gallery as `POST /v0/captures/list` answers it with
    /// no filter, newest first. Read when the daemon changes the gallery (a Capture saved, a video
    /// started or stopped, a manifest rewritten, an import, a delete) and when a package comes or
    /// goes in the gallery folder outside Trail (Finder; FSEvents). The
    /// safety read is 5 min with the folder watched, 30 s on a host without folder events.
    static func captures(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "captures",
            topicClass: .state,
            scope: .global,
        ) { _, _ in
            StateObservationFeed<Components.Schemas.CaptureListResponse>(values: {
                SignaledObservationSource(
                    name: "captures",
                    safetyInterval: FileTreeWatcher.isAvailable ? .seconds(300) : .seconds(30),
                    debounce: .milliseconds(150),
                    signals: {
                        ChangeSignals.merged(
                            [application.captureChanges()] + [application.captureFolderChanges()].compactMap { $0 }
                        )
                    },
                    read: {
                        let captures = try await application.listCaptures(deviceID: nil, kind: nil)
                        return Components.Schemas.CaptureListResponse(
                            captures: try captures.map(DaemonWireMapper.capture),
                            metadata: DaemonWireMapper.metadata(
                                correlationID: "observation",
                                protocolVersion: .current
                            )
                        )
                    }
                ).values()
            })
        }
    }
}
