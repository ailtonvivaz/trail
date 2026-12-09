import Foundation

public enum H264ChunkDecision: Equatable, Sendable {
    case configure
    case renderKeyframe
    case renderDelta
    case dropUntilKeyframe
}

public struct H264DecodeGate: Equatable, Sendable {
    public init() {}

    public private(set) var epoch: UInt64?
    public private(set) var hasConfiguration = false
    public private(set) var awaitingKeyframe = true

    public mutating func receive(kind: H264ChunkKind, epoch nextEpoch: UInt64) -> H264ChunkDecision {
        if epoch != nextEpoch {
            epoch = nextEpoch
            hasConfiguration = false
            awaitingKeyframe = true
        }
        switch kind {
        case .configuration:
            hasConfiguration = true
            awaitingKeyframe = true
            return .configure
        case .keyframe:
            guard hasConfiguration else { return .dropUntilKeyframe }
            awaitingKeyframe = false
            return .renderKeyframe
        case .delta:
            guard hasConfiguration, !awaitingKeyframe else { return .dropUntilKeyframe }
            return .renderDelta
        }
    }

    public mutating func renderRejected() {
        awaitingKeyframe = true
    }

    public mutating func reset() {
        epoch = nil
        hasConfiguration = false
        awaitingKeyframe = true
    }
}

public enum H264ChunkKind: Equatable, Sendable {
    case configuration
    case keyframe
    case delta
}

