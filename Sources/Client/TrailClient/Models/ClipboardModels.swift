public enum ClipboardContract {
    public static let maximumUTF8Bytes = 4 * 1_024 * 1_024

    public static func validate(text: String) throws {
        let byteCount = text.utf8.count
        guard byteCount <= maximumUTF8Bytes else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Clipboard text exceeds the 4 MiB UTF-8 limit.",
                details: [
                    .init(key: "maximumBytes", value: String(maximumUTF8Bytes)),
                    .init(key: "actualBytes", value: String(byteCount)),
                ]
            )
        }
    }
}

public struct ClipboardReadResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let text: String
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        text: String,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.text = text
        self.metadata = metadata
    }
}

public struct ClipboardWriteResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let byteCount: Int
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        byteCount: Int,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.byteCount = byteCount
        self.metadata = metadata
    }
}
