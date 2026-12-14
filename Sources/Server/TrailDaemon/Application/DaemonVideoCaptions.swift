import Foundation
import TrailLogging
import TrailRuntime

/// The captions of a stopped video: the screen reader's speech its timeline kept, through the one
/// rule in `ScreenVideoCaptions`.
enum DaemonVideoCaptions {
    private static let logger = TrailLogger(.daemon, "captures")

    /// Empty when the video has no speech, is still recording, or its timeline cannot be read.
    static func read(_ video: DaemonCaptureManifest.Video, directory: URL) -> [ScreenVideoCaption] {
        guard let duration = video.durationNanoseconds else { return [] }
        let text: String
        do {
            text = try String(contentsOf: directory.appendingPathComponent(video.timeline), encoding: .utf8)
        } catch {
            logger.debug("Video timeline unreadable; exporting without captions", ["error.type": .type(of: error)])
            return []
        }
        let decoder = JSONDecoder()
        var events: [ScreenVideoEvent] = []
        for line in text.split(separator: "\n") where line.contains("\"speech\"") {
            // A line cut by a crash is the only one that can fail; the rest still count.
            guard let event = try? decoder.decode(ScreenVideoEvent.self, from: Data(line.utf8)) else { continue }
            events.append(event)
        }
        return ScreenVideoCaptions.captions(from: events, duration: duration)
    }
}

#if canImport(TrailMedia)
import TrailMedia

extension DaemonVideoCaptions {
    static func media(_ captions: [ScreenVideoCaption]) -> [VideoCaption] {
        captions.map {
            VideoCaption(text: $0.text, start: Double($0.start) / 1e9, end: Double($0.end) / 1e9)
        }
    }

    /// Writes the captions as SubRip beside `video` (same name, `.srt`), replacing an older one of
    /// the same export; nil when there is nothing to write. A file that cannot be written leaves
    /// the export without it (logged).
    static func writeSubRip(_ captions: [ScreenVideoCaption], beside video: URL) -> URL? {
        let file = video.deletingPathExtension().appendingPathExtension("srt")
        do {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            guard !captions.isEmpty else { return nil }
            try Data(SubRipFormat.text(media(captions)).utf8).write(to: file, options: .atomic)
            return file
        } catch {
            logger.debug(
                "Video captions not written",
                ["file": .private(file.lastPathComponent), "error.type": .type(of: error)]
            )
            return nil
        }
    }
}
#endif
