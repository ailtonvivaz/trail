import Foundation
import TrailLogging
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class DaemonInterprocessLock: Sendable {
    private static let logger = TrailLogger(.daemon, "interprocess-lock")

    let lockURL: URL
    private let descriptor: Mutex<Int32?>

    private init(lockURL: URL, descriptor: Int32) {
        self.lockURL = lockURL
        self.descriptor = Mutex(descriptor)
    }

    deinit {
        assert(
            descriptor.withLock { $0 == nil },
            "DaemonInterprocessLock leaked without an explicit release(): \(lockURL.path)"
        )
    }

    var isHeld: Bool {
        descriptor.withLock { $0 != nil }
    }

    static func acquire(at lockURL: URL) throws -> DaemonInterprocessLock {
        guard lockURL.isFileURL else {
            throw DaemonInfrastructureError.invalidState("lock_must_be_file_url")
        }

#if canImport(Darwin) || canImport(Glibc)
        try DaemonSecureFile.prepareDirectory(lockURL.deletingLastPathComponent())
        let descriptor = open(
            lockURL.path,
            O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
            mode_t(DaemonSecureFile.userFilePermissions)
        )
        guard descriptor >= 0 else {
            throw DaemonInfrastructureError.ioFailure(
                operation: "open_lock",
                path: lockURL.path,
                code: errno
            )
        }
        var information = stat()
        guard fstat(descriptor, &information) == 0 else {
            let code = errno
            Self.closeBestEffort(descriptor, path: lockURL.path, context: "fstat_lock_failed")
            throw DaemonInfrastructureError.ioFailure(
                operation: "fstat_lock",
                path: lockURL.path,
                code: code
            )
        }
        guard information.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              information.st_uid == geteuid()
        else {
            Self.closeBestEffort(descriptor, path: lockURL.path, context: "invalid_lock_file")
            throw DaemonInfrastructureError.invalidState("lock_is_not_user_owned_regular_file")
        }
        guard fchmod(descriptor, mode_t(DaemonSecureFile.userFilePermissions)) == 0 else {
            let code = errno
            Self.closeBestEffort(descriptor, path: lockURL.path, context: "fchmod_lock_failed")
            throw DaemonInfrastructureError.ioFailure(
                operation: "fchmod_lock",
                path: lockURL.path,
                code: code
            )
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Self.closeBestEffort(descriptor, path: lockURL.path, context: "acquire_lock_failed")
            if code == EWOULDBLOCK || code == EAGAIN {
                throw DaemonInfrastructureError.lockAlreadyHeld(path: lockURL.path)
            }
            throw DaemonInfrastructureError.ioFailure(
                operation: "acquire_lock",
                path: lockURL.path,
                code: code
            )
        }
        return DaemonInterprocessLock(lockURL: lockURL, descriptor: descriptor)
#else
        throw DaemonInfrastructureError.unsupportedPlatform(operation: "interprocess_lock")
#endif
    }

    func release() throws {
#if canImport(Darwin) || canImport(Glibc)
        let heldDescriptor = descriptor.withLock { descriptor -> Int32? in
            defer { descriptor = nil }
            return descriptor
        }
        guard let heldDescriptor else { return }

        guard flock(heldDescriptor, LOCK_UN) == 0 else {
            let code = errno
            Self.closeBestEffort(
                heldDescriptor,
                path: lockURL.path,
                context: "release_lock_failed"
            )
            throw DaemonInfrastructureError.ioFailure(
                operation: "release_lock",
                path: lockURL.path,
                code: code
            )
        }
        guard close(heldDescriptor) == 0 else {
            throw DaemonInfrastructureError.ioFailure(
                operation: "close_lock",
                path: lockURL.path,
                code: errno
            )
        }
#else
        throw DaemonInfrastructureError.unsupportedPlatform(operation: "interprocess_unlock")
#endif
    }

#if canImport(Darwin) || canImport(Glibc)
    private static func closeBestEffort(_ descriptor: Int32, path: String, context: String) {
        guard close(descriptor) != 0 else { return }
        let code = errno
        logger.debug(
            "Best-effort lock descriptor close failed.",
            ["context": .private(context), "path": .private(path), "errno": .public(code)]
        )
    }
#endif
}
