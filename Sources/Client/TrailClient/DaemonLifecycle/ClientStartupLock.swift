import Foundation
import TrailLogging
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class ClientStartupLock: Sendable {
    private static let logger = TrailLogger(.client, "startup-lock")

    let url: URL
    private let descriptor: Mutex<Int32?>

    private init(url: URL, descriptor: Int32) {
        self.url = url
        self.descriptor = Mutex(descriptor)
    }

    deinit {
        assert(
            descriptor.withLock { $0 == nil },
            "ClientStartupLock leaked without an explicit release(): \(url.path)"
        )
    }

    var isHeld: Bool { descriptor.withLock { $0 != nil } }

    static func tryAcquire(at url: URL) throws -> ClientStartupLock? {
#if canImport(Darwin) || canImport(Glibc)
        try prepareDirectory(url.deletingLastPathComponent())
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon startup lock could not be opened.")
        }
        var status = stat()
        guard fstat(fd, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_uid == geteuid()
        else {
            closeBestEffort(fd, path: url.path, context: "invalid_startup_lock")
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon startup lock is not a user-owned regular file."
            )
        }
        guard fchmod(fd, mode_t(0o600)) == 0 else {
            closeBestEffort(fd, path: url.path, context: "secure_startup_lock_failed")
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon startup lock permissions could not be secured.")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            closeBestEffort(fd, path: url.path, context: "acquire_startup_lock_failed")
            if code == EWOULDBLOCK || code == EAGAIN { return nil }
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon startup lock could not be acquired.")
        }
        return ClientStartupLock(url: url, descriptor: fd)
#else
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "Daemon startup locking is unavailable on this host."
        )
#endif
    }

    func release() throws {
#if canImport(Darwin) || canImport(Glibc)
        let fd = descriptor.withLock { value -> Int32? in
            defer { value = nil }
            return value
        }
        guard let fd else { return }
        guard flock(fd, LOCK_UN) == 0 else {
            Self.closeBestEffort(fd, path: url.path, context: "release_startup_lock_failed")
            throw TrailClientError(code: .internal, message: "The daemon startup lock could not be released.")
        }
        guard close(fd) == 0 else {
            throw TrailClientError(code: .internal, message: "The daemon startup lock descriptor could not be closed.")
        }
#else
        throw TrailClientError(
            code: .hostTransportUnavailable,
            message: "Daemon startup locking is unavailable on this host."
        )
#endif
    }

    private static func prepareDirectory(_ url: URL) throws {
        guard url.isFileURL else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon state directory must be a file URL."
            )
        }
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
#if canImport(Darwin) || canImport(Glibc)
        var status = stat()
        guard lstat(url.path, &status) == 0,
              status.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              status.st_uid == geteuid()
        else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The daemon state directory is not a user-owned directory."
            )
        }
        guard chmod(url.path, mode_t(0o700)) == 0 else {
            throw TrailClientError(code: .daemonUnavailable, message: "The daemon state directory permissions could not be secured.")
        }
#endif
    }

#if canImport(Darwin) || canImport(Glibc)
    private static func closeBestEffort(_ descriptor: Int32, path: String, context: StaticString) {
        guard close(descriptor) != 0 else { return }
        let code = errno
        logger.debug(
            "Best-effort startup lock descriptor close failed.",
            ["context": .public(context), "path": .private(path), "errno": .public(code)]
        )
    }
#endif
}
