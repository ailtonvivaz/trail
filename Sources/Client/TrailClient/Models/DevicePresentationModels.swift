public struct DevicePresentationResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let metadata: ResponseMetadata

    public init(deviceID: String, metadata: ResponseMetadata) {
        self.deviceID = deviceID
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId"
        case metadata
    }
}
