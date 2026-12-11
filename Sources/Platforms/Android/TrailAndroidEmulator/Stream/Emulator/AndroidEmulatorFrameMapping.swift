import Foundation
import TrailAndroidShared
import TrailRuntime

/// The file the Emulator writes each streamed frame into (`ImageTransport` MMAP): Trail owns it,
/// sizes it for the largest frame it asks for, maps it shared and passes its `file://` URL. A frame
/// message then carries only the format; the pixels are read here. Measured against frames in the
/// message: −43% host CPU, 4× less memory.
///
/// The Emulator may write the next frame while one is read (0.55% of frames under a scroll); the
/// next notification replaces it within a frame, so the last frame of any motion is whole.
final class AndroidEmulatorFrameMapping: @unchecked Sendable {
    let url: URL
    let byteCount: Int
    private(set) var base: UnsafeMutableRawPointer?

    /// Creates `url` afresh and maps it. The directory must exist (and be private:
    /// `AndroidEmulatorFramesDirectory.preparePrivate`). A file or link already there is removed
    /// first and the new one is created exclusively, never following a link.
    init(url: URL, byteCount: Int) throws {
        precondition(byteCount > 0)
        self.url = url.standardizedFileURL
        self.byteCount = byteCount
        let path = self.url.path
        guard Self.removeFile(at: self.url) else { throw Self.failure("unlink", path: path) }
        let descriptor = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.failure("open", path: path) }
        defer { close(descriptor) }
        guard ftruncate(descriptor, off_t(byteCount)) == 0 else { throw Self.failure("ftruncate", path: path) }
        guard let pointer = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0),
              pointer != MAP_FAILED
        else { throw Self.failure("mmap", path: path) }
        base = pointer
    }

    deinit { unmap() }

    /// The handle the Emulator takes in `ImageTransport.handle`: `file://` and the literal path. The
    /// Emulator strips the scheme and opens the rest as is, so a percent-encoded URL
    /// (`Application%20Support`, the app's own data folder) names a file that does not exist and
    /// every frame request fails.
    var handle: String { "file://" + url.path }

    /// Unmaps and deletes the file. Returns whether it is gone (absence proof for teardown).
    @discardableResult
    func remove() -> Bool {
        unmap()
        return Self.removeFile(at: url)
    }

    /// Deletes a file left by an earlier generation or an inconclusive teardown.
    static func removeFile(at url: URL) -> Bool {
        let path = url.path
        if unlink(path) == 0 || errno == ENOENT { return true }
        debugLog("android_emulator_frame_mapping_unlink_failed path=\(path) errno=\(errno)")
        return !FileManager.default.fileExists(atPath: path)
    }

    private func unmap() {
        guard let base else { return }
        self.base = nil
        if munmap(base, byteCount) != 0 {
            Self.debugLog("android_emulator_frame_mapping_munmap_failed path=\(url.path) errno=\(errno)")
        }
    }

    private static func failure(_ call: String, path: String) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "The Android Emulator frame mapping could not be created.",
            retryable: true,
            details: [
                .init(key: "operation", value: call),
                .init(key: "errno", value: String(errno)),
                .init(key: "path", value: path),
            ]
        )
    }

    private static func debugLog(_ message: String) {
        AndroidLog.stream.debug("\(message, privacy: .private)")
    }
}
