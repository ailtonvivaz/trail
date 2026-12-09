import Foundation
import TrailRuntime

struct DaemonApplicationIconDescriptorResult: Sendable, Hashable {
    let deviceID: DeviceID
    let sessionID: String
    let generation: UInt64
    let descriptor: TrailRuntime.ApplicationIconDescriptor
    let unchanged: Bool
    let assetAvailable: Bool
}

struct DaemonApplicationIconAsset: Sendable, Hashable {
    let deviceID: DeviceID
    let applicationID: String
    let revision: String
    let sha256: String
    let mediaType: String
    let data: Data
}

actor DaemonApplicationIconStore {
    private struct Identity: Hashable {
        let deviceID: DeviceID
        let applicationID: String
    }

    private let maximumEntries = 32
    private var entries: [Identity: DaemonApplicationIconAsset] = [:]
    private var order: [Identity] = []

    func cache(
        _ result: DaemonApplicationIconResult,
        revisionHint: String?
    ) throws -> DaemonApplicationIconDescriptorResult {
        let descriptor = result.icon.descriptor
        let unchanged = descriptor.revision != nil && descriptor.revision == revisionHint
        if let data = result.icon.data,
           let revision = descriptor.revision,
           let sha256 = descriptor.sha256,
           let mediaType = descriptor.mediaType
        {
            let identity = Identity(
                deviceID: result.deviceID,
                applicationID: descriptor.applicationID
            )
            entries[identity] = .init(
                deviceID: result.deviceID,
                applicationID: descriptor.applicationID,
                revision: revision,
                sha256: sha256,
                mediaType: mediaType,
                data: data
            )
            order.removeAll { $0 == identity }
            order.append(identity)
            while order.count > maximumEntries {
                entries.removeValue(forKey: order.removeFirst())
            }
        }
        return .init(
            deviceID: result.deviceID,
            sessionID: result.sessionID,
            generation: result.generation,
            descriptor: descriptor,
            unchanged: unchanged,
            assetAvailable: result.icon.data != nil && !unchanged
        )
    }

    func asset(
        deviceID: DeviceID,
        applicationID: String,
        revision: String,
        sha256: String
    ) throws -> DaemonApplicationIconAsset {
        let identity = Identity(deviceID: deviceID, applicationID: applicationID)
        guard let asset = entries[identity],
              asset.revision == revision,
              asset.sha256 == sha256
        else {
            throw TrailError(
                code: .targetNotFound,
                message: "The requested application icon asset is not in the daemon cache.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "applicationId", value: applicationID),
                ]
            )
        }
        return asset
    }
}
