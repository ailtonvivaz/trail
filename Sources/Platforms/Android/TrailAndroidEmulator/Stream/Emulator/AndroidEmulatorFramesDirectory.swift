import Crypto
import Foundation
import TrailRuntime

/// Where the screen stream keeps the file the Emulator writes frames into (one per Session
/// generation, removed at teardown).
///
/// On the Mac, Trail's own cache. On Linux the Emulator refuses a shared-memory file outside its own
/// list (`/tmp/android-$USER`, `/tmp`, `/dev/shm`, `$XDG_RUNTIME_DIR/avd/running`; measured
/// with emulator 37.3.10: "Rejected shared memory handle … not inside a directory that the
/// emulator allows"), so the file goes under `$XDG_RUNTIME_DIR/avd/running`: tmpfs (frames never
/// touch the disk) and private to the user, unlike `/dev/shm` and `/tmp`, where another user could
/// create the folder first. Without a runtime directory, the Emulator's own `/tmp/android-$USER`.
/// The folder name carries a digest of Trail's data directory, so two daemons (two Debug worktrees)
/// never share a frames file.
enum AndroidEmulatorFramesDirectory {
    static func resolve(
        dataDirectory: URL,
        cacheDirectory: URL,
        host: AndroidRepositoryHost = .current,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        guard host.os == "linux" else {
            return cacheDirectory.appendingPathComponent("emulator-frames", isDirectory: true)
        }
        let digest = SHA256.hash(data: Data(dataDirectory.standardizedFileURL.path.utf8))
            .prefix(6).map { String(format: "%02x", $0) }.joined()
        let folder = "trail-frames-\(digest)"
        if let runtime = environment["XDG_RUNTIME_DIR"], !runtime.isEmpty {
            return URL(fileURLWithPath: runtime, isDirectory: true)
                .appendingPathComponent("avd/running", isDirectory: true)
                .appendingPathComponent(folder, isDirectory: true)
        }
        // The Emulator names its folder after `USER`; without it, the account's own name.
        let user = environment["USER"].flatMap { $0.isEmpty ? nil : $0 } ?? accountName()
        return URL(fileURLWithPath: "/tmp/android-\(user)", isDirectory: true)
            .appendingPathComponent(folder, isDirectory: true)
    }

    /// Creates `folder` private to this user (0700) and refuses it, or its parent, when it is not a
    /// real folder this user owns and nobody else can write: under `/tmp` another user could create
    /// either first and swap the frames file (the screen, secure content included) for a link.
    static func preparePrivate(_ folder: URL) throws {
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        for directory in [folder.deletingLastPathComponent(), folder] {
            var status = stat()
            guard lstat(directory.path, &status) == 0 else {
                throw unsafeFolder(directory, reason: "errno \(errno)")
            }
            guard status.st_mode & S_IFMT == S_IFDIR else {
                throw unsafeFolder(directory, reason: "not a folder")
            }
            guard status.st_uid == getuid() else {
                throw unsafeFolder(directory, reason: "owned by another user")
            }
            guard status.st_mode & 0o022 == 0 else {
                throw unsafeFolder(directory, reason: "others can write in it")
            }
        }
    }

    private static func accountName() -> String {
        guard let entry = getpwuid(getuid()), let name = entry.pointee.pw_name else { return "\(getuid())" }
        return String(cString: name)
    }

    private static func unsafeFolder(_ directory: URL, reason: String) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "Trail will not keep the Emulator's screen frames in \(directory.path): \(reason).",
            details: [.init(key: "capability", value: "screenStream")]
        )
    }
}
