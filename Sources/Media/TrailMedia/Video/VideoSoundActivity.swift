import AVFoundation

/// Where a recording's sound can be heard, on the recording clock. A pause is edited only where
/// the picture is still and the sound is silent: these stretches are never cut or sped up.
public enum VideoSoundActivity {
    /// Peak level at or above which a window counts as sound (about −50 dBFS).
    public static let audibleLevel: Float = 0.003_2
    static let windowNanoseconds: UInt64 = 20_000_000
    /// Kept on each side of a sound so its fade-in and tail are not clipped.
    static let paddingNanoseconds: UInt64 = 100_000_000
    private static let analysisSampleRate = 16_000.0

    /// True when a recorded movie carries its own sound track. That sound was never checked
    /// for silence, so a recording with it keeps its timing.
    public nonisolated(nonsending) static func hasSound(in files: [URL]) async throws -> Bool {
        for file in files {
            try Task.checkCancellation()
            if try await !AVURLAsset(url: file).loadTracks(withMediaType: .audio).isEmpty { return true }
        }
        return false
    }

    /// The audible stretches of `file`, laid at `startNanoseconds` on a recording of `duration`.
    /// Time the file does not cover counts as audible: nothing proves it silent. The reader holds
    /// its thread: call inside `VideoExportQueue.run`.
    public nonisolated(nonsending) static func audibleRanges(
        file: URL, startNanoseconds: UInt64, duration: UInt64
    ) async throws -> [Range<UInt64>] {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw VideoExportIssue.audio
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: analysisSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw VideoExportIssue.audio }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? VideoExportIssue.audio }
        defer { reader.cancelReading() }

        let perWindow = Int(analysisSampleRate * Double(windowNanoseconds) / 1e9)
        var peaks: [Float] = []
        var peak: Float = 0
        var filled = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var values = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let status = values.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { throw VideoExportIssue.audio }
            for value in values {
                // A value that is not a number cannot prove silence.
                peak = max(peak, value.isNaN ? .infinity : abs(value))
                filled += 1
                if filled == perWindow {
                    peaks.append(peak)
                    peak = 0
                    filled = 0
                }
            }
        }
        guard reader.status == .completed else { throw reader.error ?? VideoExportIssue.audio }
        if filled > 0 { peaks.append(peak) }
        return ranges(peaks: peaks, start: startNanoseconds, duration: duration)
    }

    /// Audible stretches from per-window peaks that start at `start`, padded, merged and clipped
    /// to `duration`. Before `start` and after the last window nothing was heard or proven silent.
    static func ranges(
        peaks: [Float], start: UInt64, duration: UInt64,
        audible: Float = audibleLevel,
        window: UInt64 = windowNanoseconds, padding: UInt64 = paddingNanoseconds
    ) -> [Range<UInt64>] {
        guard duration > 0 else { return [] }
        var found: [Range<UInt64>] = []
        if start > 0 { found.append(0 ..< min(start, duration)) }
        var index = 0
        while index < peaks.count {
            // `!(peak < audible)` also takes a peak that is not a number as sound.
            if peaks[index] < audible {
                index += 1
                continue
            }
            let first = index
            while index < peaks.count, !(peaks[index] < audible) { index += 1 }
            let lower = start + UInt64(first) * window
            let upper = start + UInt64(index) * window
            found.append((lower - min(lower, padding)) ..< min(duration, upper + padding))
        }
        let covered = start + UInt64(peaks.count) * window
        if covered < duration { found.append(covered ..< duration) }
        var merged: [Range<UInt64>] = []
        for range in found.sorted(by: { $0.lowerBound < $1.lowerBound }) where range.lowerBound < duration {
            let clipped = range.lowerBound ..< min(range.upperBound, duration)
            guard !clipped.isEmpty else { continue }
            if let last = merged.last, clipped.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound ..< max(last.upperBound, clipped.upperBound)
            } else {
                merged.append(clipped)
            }
        }
        return merged
    }
}
