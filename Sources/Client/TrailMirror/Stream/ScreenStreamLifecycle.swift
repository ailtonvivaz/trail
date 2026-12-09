import TrailLogging
import Foundation
import TrailClient

public enum ScreenStreamPresentationState: Hashable, Sendable {
    case idle
    case connecting(attempt: Int)
    case waitingForKeyframe
    case ready(epoch: UInt64, geometry: MirrorStreamGeometry)
    case reconnecting(attempt: Int)
    case suspended
    case closed
    case failed(MirrorStreamFailure)

    /// The stream is open to the daemon. A new display target waits for its keyframe while the
    /// connection, and the gesture going through it, stays live.
    public var acceptsInput: Bool {
        switch self {
        case .ready, .waitingForKeyframe: true
        case .idle, .connecting, .reconnecting, .suspended, .closed, .failed: false
        }
    }

    /// The mirror shows the device now (a restart inside the Session keeps it so).
    public var isLive: Bool {
        if case .ready = self { return true }
        return false
    }
}

public enum ScreenStreamLifecycleEvent: Hashable, Sendable {
    case connect(attempt: Int)
    case configured(epoch: UInt64)
    case ready(epoch: UInt64, geometry: MirrorStreamGeometry)
    case reconnecting(attempt: Int)
    case closed
    case failed(MirrorStreamFailure)
}

public enum ScreenStreamLifecycleReducer {
    public static func reduce(
        _ state: ScreenStreamPresentationState,
        _ event: ScreenStreamLifecycleEvent
    ) -> ScreenStreamPresentationState {
        switch event {
        case let .connect(attempt):
            .connecting(attempt: attempt)
        case .configured:
            .waitingForKeyframe
        case let .ready(epoch, geometry):
            .ready(epoch: epoch, geometry: geometry)
        case let .reconnecting(attempt):
            .reconnecting(attempt: attempt)
        case .closed:
            .closed
        case let .failed(error):
            .failed(error)
        }
    }
}

/// Why the stream gave up: the code a log names it by, whether trying again can help, and the
/// client error behind it when there is one (each app words it for its people).
public struct MirrorStreamFailure: Hashable, Sendable {
    public let technicalCode: String
    public let retryable: Bool
    public let clientError: TrailClientError?

    public init(technicalCode: String, retryable: Bool, clientError: TrailClientError?) {
        self.technicalCode = technicalCode
        self.retryable = retryable
        self.clientError = clientError
    }

    /// The default reading: a client error says itself whether it is retryable; anything else
    /// (a dropped socket, a decode error) is worth another try.
    public init(_ error: any Error) {
        let clientError = error as? TrailClientError
        self.init(
            technicalCode: MirrorLog.technicalCode(error),
            retryable: clientError?.retryable ?? true,
            clientError: clientError
        )
    }
}

public enum ScreenStreamReconnectPolicy {
    public static func nextAttempt(after attempt: Int) -> Int {
        attempt == Int.max ? Int.max : attempt + 1
    }

    public static func delay(afterFailedAttempt attempt: Int) -> Duration {
        let exponent = min(max(0, attempt - 1), 3)
        return .milliseconds(min(250 * (1 << exponent), 2_000))
    }
}
