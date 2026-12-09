import Foundation
import TrailRuntime
import TrailAPITypes

extension ObservationTopicRegistry {
    /// `deepLinks` (global, state): one application's saved Deep Links as the saved Deep Links list
    /// answers them. The library lives in the daemon's data folder and only the daemon writes it:
    /// read after every link saved or deleted through the daemon (any client), plus a 30 s safety
    /// read. Params: `applicationId` (required).
    static func deepLinks(application: DaemonApplication) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: "deepLinks",
            topicClass: .state,
            scope: .global,
        ) { key, _ in
            guard Set(key.parameters.keys) == ["applicationId"],
                  let applicationID = key.parameters["applicationId"], !applicationID.isEmpty
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The deepLinks topic takes exactly one parameter, applicationId.",
                    details: [.init(key: "field", value: "applicationId")]
                )
            }
            return StateObservationFeed<Components.Schemas.SavedDeepLinkCollectionResponse>(values: {
                SignaledObservationSource(
                    name: "deepLinks",
                    safetyInterval: .seconds(30),
                    debounce: .milliseconds(150),
                    signals: { application.deepLinkChanges(applicationID: applicationID) },
                    read: {
                        DaemonWireMapper.savedDeepLinks(
                            try await application.savedDeepLinks(applicationID: applicationID),
                            correlationID: "observation",
                            protocolVersion: .current
                        )
                    }
                ).values()
            })
        }
    }
}
