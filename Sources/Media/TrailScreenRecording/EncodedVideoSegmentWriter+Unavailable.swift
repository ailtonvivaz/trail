#if !canImport(AVFoundation) && !os(Linux)
    import Foundation
    import TrailRuntime

    /// Hosts without an MP4 writer yet (Windows): opening a segment says so, and the recording
    /// fails with `capability_unavailable` before it starts.
    final class EncodedVideoSegmentWriter {
        let visibleSize: ScreenPixelSize

        init(url _: URL, codec _: ScreenStreamCodec, configurationData _: Data, visibleSize _: ScreenPixelSize?) throws {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Screen video is not available on this host yet.",
                details: [.init(key: "capability", value: "screenVideo")]
            )
        }

        func write(_: EncodedVideoSample) -> EncodedVideoSampleWrite { .skipped }

        nonisolated(nonsending) func finish(endNanoseconds _: UInt64) async -> TrailError? { nil }

        func cancel() {}
    }
#endif
