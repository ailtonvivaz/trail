import TrailLogging
import Foundation

/// App-wide memory of each device's last portrait shell, kept across workspace switches and,
/// when given a directory, across launches. A workspace seeds its frame from here synchronously,
/// so a known device shows its shell on the first render; the daemon refresh only revalidates.
@MainActor
public final class DeviceFrameLibrary {
    private var frames: [String: MirrorDeviceFrame] = [:]
    private let directory: URL?

    /// `nil` keeps frames in memory only (tests, previews).
    public init(directory: URL? = nil) {
        self.directory = directory
    }

    /// Frames kept under Application Support/`appFolder`/DeviceFrames (on iOS, the app's own
    /// container; a cache the system may not purge, so a known device keeps its shell offline).
    public static func persistent(appFolder: String) -> DeviceFrameLibrary {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(appFolder, isDirectory: true)
            .appendingPathComponent("DeviceFrames", isDirectory: true)
        return DeviceFrameLibrary(directory: base)
    }

    public func frame(for deviceID: String) -> MirrorDeviceFrame? {
        if let frame = frames[deviceID] { return frame }
        guard let url = fileURL(for: deviceID) else { return nil }
        do {
            let frame = try JSONDecoder().decode(MirrorDeviceFrame.self, from: Data(contentsOf: url))
            frames[deviceID] = frame
            return frame
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            MirrorLog.stream.debug(
                "Cached device frame unreadable device=\(deviceID, privacy: .id) \(error: error)"
            )
            return nil
        }
    }

    /// Remembers only upright shells: a rotated live frame would not fit the next launch.
    public func store(_ frame: MirrorDeviceFrame, for deviceID: String) {
        guard frame.screenGeometry.orientation == "portrait", frames[deviceID] != frame else { return }
        frames[deviceID] = frame
        guard let url = fileURL(for: deviceID) else { return }
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try JSONEncoder().encode(frame).write(to: url, options: .atomic)
            } catch {
                await MainActor.run {
                    MirrorLog.stream.debug(
                        "Device frame cache write failed device=\(deviceID, privacy: .id) \(error: error)"
                    )
                }
            }
        }
    }

    private func fileURL(for deviceID: String) -> URL? {
        let safe = deviceID.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return directory?.appendingPathComponent(String(safe) + ".json", isDirectory: false)
    }
}
