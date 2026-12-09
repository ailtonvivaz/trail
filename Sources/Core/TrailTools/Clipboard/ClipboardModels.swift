import TrailRuntime

public enum ClipboardContract {
    public static let maximumUTF8Bytes = 4 * 1_024 * 1_024

    public static func validate(text: String) throws {
        let byteCount = text.utf8.count
        guard byteCount <= maximumUTF8Bytes else {
            throw TrailError(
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
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let text: String

    public init(deviceID: DeviceID, sessionID: String, generation: UInt64, text: String) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.text = text
    }
}

public struct ClipboardWriteResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let byteCount: Int

    public init(deviceID: DeviceID, sessionID: String, generation: UInt64, byteCount: Int) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.byteCount = byteCount
    }
}
