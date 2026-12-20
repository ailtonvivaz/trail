#if canImport(TrailMedia)
import Accelerate
import AVFoundation
import Foundation
import TrailLogging
import TrailMedia
import TrailRuntime

extension DaemonCaptureExportOptions {
    func timing(_ plan: VideoEditPlan?, recordedDuration: UInt64? = nil) -> VideoExportTiming {
        let bitRate: VideoBitRate = compact ? .compact : .original
        guard let plan, !plan.edits.isEmpty else {
            return VideoExportTiming(
                bitRate: bitRate, recordedDuration: plan?.duration ?? recordedDuration,
                requiresAllTracks: mode != .original
            )
        }
        let margin = Double(context ?? VideoEditPlan.defaultContext) / 1e9
        return VideoExportTiming(
            clock: plan.timeMap, bitRate: bitRate, context: mode == .highlights ? margin / 2 : margin
        )
    }
}

/// Resolve evidence once, before choosing a renderer. A missing or partial recording
/// cannot corroborate even an explicitly marked wait.
enum DaemonVideoEdits {
    private static let logger = TrailLogger(.daemon, "captures")

    static func plan(
        _ video: DaemonCaptureManifest.Video,
        directory: URL,
        options: DaemonCaptureExportOptions,
        foldable: Bool = false
    ) async throws -> VideoEditPlan? {
        guard options.mode != .original else { return nil }
        guard let duration = video.durationNanoseconds, duration <= Int64.max,
              options.confirmedPauses.allSatisfy({ $0.upperBound <= duration }),
              options.restored.allSatisfy({ $0.upperBound <= duration }),
              options.failures.allSatisfy({ $0 <= duration })
        else { throw TrailError(code: .invalidArgument, message: "Use times within the recorded video.") }

        let unchanged = VideoEditPlan(duration: duration)
        let automatic = options.confirmedPauses.isEmpty
        let pauses = automatic ? video.observedPauses ?? [] : options.confirmedPauses
        guard !foldable, !pauses.isEmpty, pauses.count <= 1_024,
              pauses.allSatisfy({ !$0.isEmpty && $0.upperBound <= duration }),
              video.endedAt != nil,
              video.segments.allSatisfy({ $0.skippedFrames == 0 || $0.identicalFrames != nil }),
              Set(video.segments.map(\.panel)).count == 1 else { return unchanged }

        return try await VideoExportQueue.run {
            do {
                let text = try String(contentsOf: directory.appendingPathComponent(video.timeline), encoding: .utf8)
                let decoder = JSONDecoder()
                let events = try text.split(separator: "\n").map {
                    try decoder.decode(ScreenVideoEvent.self, from: Data($0.utf8))
                }
                guard !events.contains(where: { $0.geometry?.display?.isFoldable == true || $0.kind == .fold }) else {
                    return unchanged
                }
                if automatic, !VideoEditPlan.boundedByGestures(pauses, events: events, duration: duration) {
                    return unchanged
                }
                // A valid JSON prefix can still be missing a segment. Its boundaries
                // must agree with the manifest before they can delimit a pause.
                let segments = video.segments.sorted { $0.startNanoseconds < $1.startNanoseconds }
                let starts = events.filter { $0.kind == .segment }.sorted { $0.t < $1.t }
                guard starts.count == segments.count else { return unchanged }
                for (start, segment) in zip(starts, segments) {
                    guard start.t == segment.startNanoseconds, start.panel == segment.panel,
                          start.pixelSize == segment.pixelSize, let file = start.file, !file.isEmpty,
                          segment.file == file || segment.file == "\(DaemonCaptureFormat.videoFolder)/\(file)"
                    else { return unchanged }
                }

                var protected: [Range<UInt64>] = []
                var soundShowsSpeech = false
                for caption in video.captions ?? [] {
                    guard caption.start < caption.end else { return unchanged }
                    protected.append(caption.start ..< caption.end)
                }
                // Sound is never cut: only silence inside a still pause is edited. A sound file
                // that cannot be read throws, and the whole video keeps its timing.
                if case .recorded(let sound) = video.sound {
                    protected += try await VideoSoundActivity.audibleRanges(
                        file: directory.appendingPathComponent(sound.file),
                        startNanoseconds: sound.startNanoseconds, duration: duration
                    )
                    // A gap is time the recorder heard nothing, which never proves silence.
                    // A truncated list leaves the other gaps unknown.
                    if sound.gapsTruncated == true {
                        protected.append(0 ..< duration)
                    }
                    // The device's sound carries the screen reader's voice, so its audible
                    // ranges keep a speech whose end the reader never reported.
                    soundShowsSpeech = true
                    for gap in sound.gaps ?? [] {
                        let start = min(duration, gap.startNanoseconds)
                        let length = min(duration - start, gap.durationNanoseconds)
                        protected.append(start ..< start + length)
                    }
                } else if try await VideoSoundActivity.hasSound(
                    in: segments.map { directory.appendingPathComponent($0.file) }
                ) {
                    protected.append(0 ..< duration)
                }
                for interruption in video.interruptions ?? [] {
                    let start = min(duration, interruption.startNanoseconds)
                    let length = min(duration - start, interruption.durationNanoseconds ?? duration)
                    protected.append(start ..< start + length)
                }
                // Require continuous corroboration from decoded pictures. A lost frame,
                // motion or a boundary between files ends the stretch of evidence.
                if let first = segments.first { protected.append(0 ..< first.startNanoseconds) }
                func makePlan(visualActivity: [Range<UInt64>] = []) -> VideoEditPlan {
                    VideoEditPlan(
                        duration: duration, mode: options.mode, confirmedPauses: pauses,
                        restored: options.restored, failures: options.failures,
                        minimumPause: options.minimumPause ?? VideoEditPlan.defaultMinimumPause,
                        context: options.context ?? VideoEditPlan.defaultContext,
                        beforeFailure: options.beforeFailure ?? VideoEditPlan.defaultBeforeFailure,
                        protected: protected, events: events, hasAudio: false, soundShowsSpeech: soundShowsSpeech, scenarioSteps: video.scenarioSteps ?? [],
                        visualActivity: visualActivity
                    )
                }
                // Decoding can only veto an edit. Skip this pass when the timeline
                // already rules out every pause, or a segment has no candidate.
                let candidates = makePlan().edits
                guard !candidates.isEmpty else { return unchanged }
                var remaining = candidates[...]
                var visualActivity: [Range<UInt64>] = []
                for (index, segment) in segments.enumerated() {
                    let end = index + 1 < segments.count ? segments[index + 1].startNanoseconds : duration
                    guard segment.startNanoseconds < end, end <= duration else { return unchanged }
                    while let first = remaining.first, first.source.upperBound <= segment.startNanoseconds {
                        remaining.removeFirst()
                    }
                    guard let first = remaining.first, first.source.lowerBound < end else { continue }
                    // An exact input run has to contain the entire minimum wait.
                    // No amount of decoding can fill in gaps in these measurements.
                    if let runs = segment.identicalFrames {
                        let minimum = options.minimumPause ?? VideoEditPlan.defaultMinimumPause
                        guard runs.contains(where: {
                            $0.endNanoseconds > $0.startNanoseconds && $0.endNanoseconds - $0.startNanoseconds >= minimum
                        }) else {
                            visualActivity.append(segment.startNanoseconds ..< end)
                            continue
                        }
                    }
                    let url = directory.appendingPathComponent(segment.file)
                    visualActivity += try await activity(
                        in: url, segment: segment, duration: end,
                        sensitivity: options.sensitivity ?? .balanced
                    )
                }
                return makePlan(visualActivity: visualActivity)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.debug("Keeping video timing because evidence is incomplete", ["error.type": .type(of: error)])
                return unchanged
            }
        }
    }

    private static func activity(
        in url: URL, segment: ScreenVideoSegment, duration: UInt64, sensitivity: VideoEditPlan.Sensitivity
    ) async throws -> [Range<UInt64>] {
        let first = segment.startNanoseconds
        var coverage = segment.identicalFrames.map {
            VideoFrameCoverage(runs: $0, bounds: first ..< duration, frames: segment.frames)
        }
        if coverage?.hasCandidates == false { return [first ..< duration] }
        let asset = AVURLAsset(url: url)
        guard try await asset.loadTracks(withMediaType: .audio).isEmpty,
              let track = try await asset.loadTracks(withMediaType: .video).first else { return [0 ..< duration] }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [0 ..< duration] }
        reader.add(output)
        guard reader.startReading() else { return [0 ..< duration] }
        defer { reader.cancelReading() }
        var protected: [Range<UInt64>] = []
        var anchor: CVPixelBuffer?
        var last: UInt64 = 0
        var start = first
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).convertScale(1_000_000_000, method: .roundHalfAwayFromZero)
            guard pts.isNumeric, pts.value >= 0, let frame = CMSampleBufferGetImageBuffer(sample) else { return [0 ..< duration] }
            let time = min(duration, UInt64(pts.value))
            coverage?.observe(time)
            if time < first { continue }
            guard time >= last else { return [0 ..< duration] }
            if let anchor, time - last <= VideoEditPlan.maximumSampleGap,
               visuallyStable(anchor, frame, sensitivity: sensitivity, hasSourceEvidence: coverage != nil) {
                if last > start { protected.append(start ..< last) }
                start = time
            } else {
                // Compare with the start of the run so gradual motion accumulates.
                anchor = frame
            }
            last = time
        }
        guard reader.status == .completed else { return [0 ..< duration] }
        if start < duration { protected.append(start ..< duration) }
        if let gaps = coverage?.unverifiedIntervals() { protected += gaps }
        return protected
    }

    private static func visuallyStable(
        _ a: CVPixelBuffer, _ b: CVPixelBuffer, sensitivity: VideoEditPlan.Sensitivity, hasSourceEvidence: Bool
    ) -> Bool {
        let width = CVPixelBufferGetWidth(a), height = CVPixelBufferGetHeight(a)
        guard width == CVPixelBufferGetWidth(b), height == CVPixelBufferGetHeight(b),
              CVPixelBufferLockBaseAddress(a, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let left = CVPixelBufferGetBaseAddress(a), let right = CVPixelBufferGetBaseAddress(b) else { return false }
        // A new keyframe can shift the edge of a glyph even for identical inputs.
        // Only allow that extra noise where pre-encode equality is also required.
        let peak: Float = hasSourceEvidence ? 32 : 16
        let bytes = width * 4
        let leftStride = CVPixelBufferGetBytesPerRow(a), rightStride = CVPixelBufferGetBytesPerRow(b)
        guard bytes > 0, height > 0, leftStride >= bytes, rightStride >= bytes else { return false }
        // Each sum is exact in Float: 16384 differences of at most 32 squared.
        let block = min(bytes, 16_384)
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: 2 * block) { scratch in
            guard let x = scratch.baseAddress else { return false }
            let y = x.advanced(by: block)
            var remaining = width * height
            for row in 0 ..< height {
                let lhs = left.advanced(by: row * leftStride).assumingMemoryBound(to: UInt8.self)
                let rhs = right.advanced(by: row * rightStride).assumingMemoryBound(to: UInt8.self)
                if memcmp(lhs, rhs, bytes) == 0 { continue }
                if sensitivity == .strict { return false }
                for offset in stride(from: 0, to: bytes, by: block) {
                    let n = vDSP_Length(min(block, bytes - offset))
                    vDSP_vfltu8(lhs.advanced(by: offset), 1, x, 1, n)
                    vDSP_vfltu8(rhs.advanced(by: offset), 1, y, 1, n)
                    vDSP_vsub(y, 1, x, 1, x, 1, n)
                    var maximum: Float = 0
                    vDSP_maxmgv(x, 1, &maximum, n)
                    if maximum > peak { return false }
                    var sum: Float = 0
                    vDSP_svesq(x, 1, &sum, n)
                    remaining -= Int(sum)
                    if remaining < 0 { return false }
                }
            }
            return true
        }
    }
}
#endif
