import Foundation
import Synchronization
import TrailRuntime

/// Records a fake screen: no pictures, only what a recording leaves behind. Every recording lasts
/// `partNanoseconds`; one that continues another starts `gapNanoseconds` after that one's end.
public final class FakeScreenVideoDevice: Sendable {
    public static let partNanoseconds: UInt64 = 10_000_000_000
    public static let gapNanoseconds: UInt64 = 3_000_000_000

    private struct State {
        var recordings: [FakeScreenVideoRecording] = []
        var refusals: [TrailError] = []
    }

    private let continuable: Bool
    private let state = Mutex(State())

    /// `continuable`: whether a recording that loses its Session is held open for the next one.
    public init(continuable: Bool) {
        self.continuable = continuable
    }

    /// Every recording started, in order.
    public var recordings: [FakeScreenVideoRecording] { state.withLock { $0.recordings } }

    /// The next starts fail with these, in order, before one works again.
    public func refuse(_ errors: [TrailError]) {
        state.withLock { $0.refusals += errors }
    }

    public func start(_ request: ScreenVideoRequest) throws -> FakeScreenVideoRecording {
        if let refusal = state.withLock({ $0.refusals.isEmpty ? nil : $0.refusals.removeFirst() }) { throw refusal }
        let video: FakeScreenVideoContinuation
        if let continuing = request.continuing as? FakeScreenVideoContinuation {
            video = continuing
        } else {
            video = FakeScreenVideoContinuation(timeline: try ScreenVideoTimeline(
                url: request.directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
                startedAtMonotonicNanoseconds: 0
            ))
        }
        let recording = FakeScreenVideoRecording(
            video: video,
            startNanoseconds: request.continuing == nil ? 0 : video.endNanoseconds + Self.gapNanoseconds,
            continuable: continuable
        )
        state.withLock { $0.recordings.append(recording) }
        return recording
    }
}

public final class FakeScreenVideoContinuation: ScreenVideoContinuation, Sendable {
    public let timeline: ScreenVideoTimeline
    private let segments = Mutex<[ScreenVideoSegment]>([])
    private let end = Mutex<UInt64>(0)

    init(timeline: ScreenVideoTimeline) {
        self.timeline = timeline
    }

    public var endNanoseconds: UInt64 { end.withLock { $0 } }

    public func finish() async -> ScreenVideoMedia {
        timeline.close()
        return ScreenVideoMedia(segments: segments.withLock { $0 }, durationNanoseconds: endNanoseconds)
    }

    fileprivate func add(from start: UInt64) {
        segments.withLock { segments in
            guard let size = try? ScreenPixelSize(width: 100, height: 200) else { return }
            segments.append(ScreenVideoSegment(
                panel: "panel-0",
                file: "panel-0/\(segments.count + 1).mp4",
                pixelSize: size,
                codec: "h264",
                startNanoseconds: start,
                frames: 1,
                skippedFrames: 0,
                byteCount: 1
            ))
        }
        end.withLock { $0 = start + FakeScreenVideoDevice.partNanoseconds }
    }
}

public final class FakeScreenVideoRecording: PlatformScreenVideoRecording, Sendable {
    private enum Closing { case open, held, stopped }

    public let startNanoseconds: UInt64
    private let video: FakeScreenVideoContinuation
    private let continuable: Bool
    private let closing = Mutex(Closing.open)
    private let failures: AsyncStream<TrailError?>
    private let failure: AsyncStream<TrailError?>.Continuation

    init(video: FakeScreenVideoContinuation, startNanoseconds: UInt64, continuable: Bool) {
        self.video = video
        self.startNanoseconds = startNanoseconds
        self.continuable = continuable
        (failures, failure) = AsyncStream.makeStream(of: TrailError?.self)
    }

    public var timeline: ScreenVideoTimeline { video.timeline }

    public var unexpectedTermination: (@Sendable () async -> TrailError?)? {
        { [failures] in
            for await error in failures { return error }
            return nil
        }
    }

    /// The screen stream ends by itself.
    public func fail(_ error: TrailError) {
        failure.yield(error)
        failure.finish()
    }

    public func suspend() -> Task<(any ScreenVideoContinuation)?, Never> {
        guard continuable else {
            return Task {
                _ = await self.stop()
                return nil
            }
        }
        close(as: .held)
        return Task { video }
    }

    public func stop() async -> ScreenVideoMedia {
        close(as: .stopped)
        return await video.finish()
    }

    private func close(as next: Closing) {
        let wasOpen = closing.withLock { current in
            defer { current = next }
            return current == .open
        }
        guard wasOpen else { return }
        video.add(from: startNanoseconds)
        failure.finish()
    }
}
