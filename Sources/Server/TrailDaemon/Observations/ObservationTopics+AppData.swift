import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

extension ObservationTopicRegistry {
    /// App Data on the channel (no reload button): the
    /// sources of one application, the content of one source and one page of one table, each the
    /// finite read its REST route does. All three are read again when the application's data
    /// folder changes (iOS Simulator: FSEvents on its container; Android Emulator: `inotifyd` run
    /// as the app on its source folders) and when the device's
    /// applications change (an install or removal also moves the iOS container). 30 s safety on
    /// both, a net for a signal source that is down.
    static func appDataTopics(application: DaemonApplication) -> [ObservationTopicDescriptor] {
        [
            appDataTopic(
                name: "appDataSources",
                parameters: ["applicationId"],
                application: application
            ) { deviceID, applicationID, _, owner -> Components.Schemas.AppDataSourcesResponse in
                try DaemonWireMapper.appDataSources(
                    try await application.listAppDataSources(
                        deviceID: deviceID,
                        request: try AppDataListSourcesRequest(applicationID: applicationID),
                        owner: owner
                    ),
                    correlationID: "observation",
                    protocolVersion: .current
                )
            },
            appDataTopic(
                name: "appDataContent",
                parameters: ["applicationId", "sourceId"],
                application: application
            ) { deviceID, applicationID, key, owner -> Components.Schemas.AppDataContentResponse in
                try DaemonWireMapper.appDataContent(
                    try await application.readAppDataContent(
                        deviceID: deviceID,
                        request: try AppDataReadContentRequest(
                            applicationID: applicationID,
                            sourceID: try Self.requiredParameter("sourceId", in: key)
                        ),
                        owner: owner
                    ),
                    correlationID: "observation",
                    protocolVersion: .current
                )
            },
            appDataTopic(
                name: "appDataTable",
                parameters: ["applicationId", "sourceId", "table", "offset", "limit", "includeInternal"],
                application: application
            ) { deviceID, applicationID, key, owner -> Components.Schemas.AppDataTableResponse in
                try DaemonWireMapper.appDataTablePage(
                    try await application.readAppDataTable(
                        deviceID: deviceID,
                        request: try Self.appDataTableRequest(applicationID: applicationID, key: key),
                        owner: owner
                    ),
                    correlationID: "observation",
                    protocolVersion: .current
                )
            },
        ]
    }

    /// `appDataTable` params: `applicationId`, `sourceId`, `table` (required); `offset` (≥ 0,
    /// default 0), `limit` (default the REST page), `includeInternal` (`true`|`false`).
    static func appDataTableRequest(applicationID: String, key: ObservationKey) throws -> AppDataReadTableRequest {
        func integer(_ name: String) throws -> Int? {
            guard let text = key.parameters[name] else { return nil }
            guard let value = Int(text) else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The appDataTable \(name) must be an integer.",
                    details: [.init(key: "field", value: name)]
                )
            }
            return value
        }
        let includeInternal: Bool
        switch key.parameters["includeInternal"] {
        case nil, "false": includeInternal = false
        case "true": includeInternal = true
        default:
            throw TrailError(
                code: .invalidArgument,
                message: "The appDataTable includeInternal must be true or false.",
                details: [.init(key: "field", value: "includeInternal")]
            )
        }
        return try AppDataReadTableRequest(
            applicationID: applicationID,
            sourceID: try requiredParameter("sourceId", in: key),
            table: try requiredParameter("table", in: key),
            offset: try integer("offset") ?? 0,
            limit: try integer("limit") ?? AppDataLimits.defaultPageLimit,
            includeInternal: includeInternal
        )
    }

    private static func appDataTopic<Value: Codable & Hashable & Sendable>(
        name: String,
        parameters allowed: Set<String>,
        application: DaemonApplication,
        read: @escaping @Sendable (DeviceID, String, ObservationKey, SessionOwnerRequest) async throws -> Value
    ) -> ObservationTopicDescriptor {
        ObservationTopicDescriptor(
            name: name,
            topicClass: .state,
            scope: .device,
        ) { key, client in
            guard let deviceID = key.deviceID else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The \(name) topic needs a device.",
                    details: [.init(key: "field", value: "deviceId")]
                )
            }
            // An unknown parameter would only split the shared observation; a malformed one would
            // be a reading that never changes. Both refuse the subscription.
            if let unknown = key.parameters.keys.first(where: { !allowed.contains($0) }) {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The \(name) topic does not take \(unknown).",
                    details: [.init(key: "field", value: unknown)]
                )
            }
            let applicationID = try Self.requiredParameter("applicationId", in: key)
            if name == "appDataTable" {
                _ = try Self.appDataTableRequest(applicationID: applicationID, key: key)
            }
            let owner = try SessionOwnerRequest(
                clientKind: .unknown,
                clientInstanceID: observerClientInstanceID,
                operation: "tools.appData.\(name)",
                correlationID: "observation-tools.appData"
            )
            return try await Self.signaledDeviceTopic(
                name: name,
                safetyInterval: .seconds(30),
                debounce: .milliseconds(300),
                signals: { deviceID, _ in
                    try await application.observeAppDataChanges(
                        deviceID: deviceID,
                        applicationID: applicationID,
                        // The open source's content: a source the platform cannot signal (Android
                        // MMKV, `android_mmkv_mmap`) adds its own cadence for this observer.
                        sourceID: name == "appDataContent" ? key.parameters["sourceId"] : nil,
                        owner: owner
                    )
                },
                recoveries: { application.deviceAvailabilityChanges() }
            ) { deviceID, key -> Value in
                try await read(deviceID, applicationID, key, owner)
            }.makeFeed(key, client)
        }
    }
}
