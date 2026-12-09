import Foundation

public enum ScreenStreamLimits {
    public static let maximumPayloadBytes = 8 * 1_024 * 1_024
    public static let maximumMailboxBytes = 1 * 1_024 * 1_024
    public static let maximumMailboxChunks = 8
}

public enum ScreenStreamCodec: String, Codable, Sendable, Hashable, CaseIterable {
    case h264
    /// A physical iPhone's native display stream. With `avcc` framing the configuration chunk
    /// carries an HEVCDecoderConfigurationRecord (hvcC).
    case hevc
}

public enum ScreenStreamFormat: String, Codable, Sendable, Hashable, CaseIterable {
    case avcc
    case annexB = "annexb"
}

public enum ScreenStreamChunkKind: String, Codable, Sendable, Hashable, CaseIterable {
    case configuration
    case keyframe
    case delta
}

public struct ScreenStreamEpoch: Codable, Sendable, Hashable, Comparable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) throws {
        guard rawValue > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "A screen stream epoch must be positive."
            )
        }
        self.rawValue = rawValue
    }

    public static func < (lhs: ScreenStreamEpoch, rhs: ScreenStreamEpoch) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(rawValue: container.decode(UInt64.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct EncodedScreenChunk: Sendable, Hashable {
    public let kind: ScreenStreamChunkKind
    public let codec: ScreenStreamCodec
    public let format: ScreenStreamFormat
    public let epoch: ScreenStreamEpoch
    public let sequence: UInt64
    public let capturedAtMonotonicNanoseconds: UInt64
    public let geometry: ScreenGeometry
    public let payload: Data

    public init(
        kind: ScreenStreamChunkKind,
        codec: ScreenStreamCodec,
        format: ScreenStreamFormat,
        epoch: ScreenStreamEpoch,
        sequence: UInt64,
        capturedAtMonotonicNanoseconds: UInt64,
        geometry: ScreenGeometry,
        payload: Data
    ) throws {
        guard sequence > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "A screen stream sequence must be positive."
            )
        }
        guard !payload.isEmpty, payload.count <= ScreenStreamLimits.maximumPayloadBytes else {
            throw TrailError(
                code: .invalidArgument,
                message: "A screen stream payload must be non-empty and bounded.",
                details: [.init(key: "maximumBytes", value: String(ScreenStreamLimits.maximumPayloadBytes))]
            )
        }
        self.kind = kind
        self.codec = codec
        self.format = format
        self.epoch = epoch
        self.sequence = sequence
        self.capturedAtMonotonicNanoseconds = capturedAtMonotonicNanoseconds
        self.geometry = geometry
        self.payload = payload
    }
}

public struct ScreenStreamStatistics: Codable, Sendable, Hashable {
    public typealias Producer = ScreenStreamProducerStatistics
    public typealias Subscriber = ScreenStreamSubscriberStatistics
    public typealias Transport = ScreenStreamTransportStatistics

    public let sampledAtMonotonicNanoseconds: UInt64
    public let epoch: ScreenStreamEpoch
    public let producer: Producer
    public let subscriber: Subscriber
    public let transport: Transport

    public init(
        sampledAtMonotonicNanoseconds: UInt64,
        epoch: ScreenStreamEpoch,
        producer: Producer,
        subscriber: Subscriber,
        transport: Transport = .zero
    ) {
        self.sampledAtMonotonicNanoseconds = sampledAtMonotonicNanoseconds
        self.epoch = epoch
        self.producer = producer
        self.subscriber = subscriber
        self.transport = transport
    }

    /// Runtime snapshots start with zero transport counters. The daemon composes its bounded
    /// writer statistics without rebuilding or mutating producer/subscriber measurements.
    public func withTransport(_ transport: Transport) -> Self {
        Self(
            sampledAtMonotonicNanoseconds: sampledAtMonotonicNanoseconds,
            epoch: epoch,
            producer: producer,
            subscriber: subscriber,
            transport: transport
        )
    }
}

public enum ScreenStreamEvent: Sendable, Hashable {
    case chunk(EncodedScreenChunk)
    case statistics(ScreenStreamStatistics)
    /// A multi-panel device's other panel while it draws (a fold lights one panel as the other
    /// goes dark): its own H.264 sequence, best effort, in the panel's native buffer layout.
    case companion(EncodedScreenChunk)
}

/// Declares whether a failed stream terminal invalidates the shared producer generation or only
/// the affected subscriber. This distinction is lifecycle-significant: subscriber backpressure
/// must never tear down a healthy Session shared by other owners.
public enum ScreenStreamTerminalDisposition: String, Codable, Sendable, Hashable, CaseIterable {
    case producerFailure = "producer_failure"
    case subscriberFailure = "subscriber_failure"
}

public struct ScreenStreamTerminal: Error, Sendable, Hashable {
    public let disposition: ScreenStreamTerminalDisposition
    public let error: TrailError

    public init(
        disposition: ScreenStreamTerminalDisposition,
        error: TrailError
    ) {
        self.disposition = disposition
        self.error = error
    }

    public static func producerFailure(_ error: TrailError) -> Self {
        Self(disposition: .producerFailure, error: error)
    }

    public static func subscriberFailure(_ error: TrailError) -> Self {
        Self(disposition: .subscriberFailure, error: error)
    }
}
