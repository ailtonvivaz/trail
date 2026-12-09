import CoreGraphics
import Foundation
import TrailClient
import TrailLogging
import TrailMedia

/// Opens a device's screen stream. Trail Desktop opens it through the local daemon; Trail Remote
/// through the paired Mac.
public protocol MirrorStreamOpening: Sendable {
    func openScreenStream(deviceID: String) async throws -> ScreenStream
}

public struct MirrorStreamOpened: Hashable, Sendable {
    public let streamID: String
    public let sessionID: String
    public let generation: UInt64
    public let reconnected: Bool

    public init(streamID: String, sessionID: String, generation: UInt64, reconnected: Bool) {
        self.streamID = streamID
        self.sessionID = sessionID
        self.generation = generation
        self.reconnected = reconnected
    }
}

public struct MirrorStreamGeometry: Hashable, Sendable {
    public let width: Int
    public let height: Int
    /// The interface's turn on the panel these frames were drawn at, declared by the stream
    /// itself; nil when the daemon does not declare it.
    public var contentRotation: ScreenContentRotation?

    public init(width: Int, height: Int, contentRotation: ScreenContentRotation? = nil) {
        self.width = width
        self.height = height
        self.contentRotation = contentRotation
    }

    public var size: CGSize { CGSize(width: width, height: height) }
}

public struct MirrorStreamMetrics: Hashable, Sendable {
    public let encodedFrames: UInt64
    public let droppedFrames: UInt64
    public let encodedBytes: UInt64

    public init(encodedFrames: UInt64, droppedFrames: UInt64, encodedBytes: UInt64) {
        self.encodedFrames = encodedFrames
        self.droppedFrames = droppedFrames
        self.encodedBytes = encodedBytes
    }
}

enum MirrorLog {
    static let stream = TrailLogger(.media, "mirror.stream")
    static let input = TrailLogger(.media, "mirror.input")
    /// The foldable's 3D mirror and its fold drives.
    static let fold = TrailLogger(.media, "mirror.fold")
    /// The device surface's delays.
    static let surface = TrailLogger(.media, "mirror.surface")
}

extension MirrorLog {
    /// The stable code a log line names a failure by.
    static func technicalCode(_ error: any Error) -> String {
        if error is CancellationError { return "cancelled" }
        if let clientError = error as? TrailClientError { return clientError.code.rawValue }
        return String(reflecting: type(of: error))
    }
}
