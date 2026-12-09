import Foundation
import TrailLogging

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum DaemonSecureFile {
    enum OwnedResource: Sendable {
        case directory
        case file

        var rejectionReason: String {
            switch self {
            case .directory:
                "state_directory_has_different_owner"
            case .file:
                "state_file_has_different_owner"
            }
        }
    }

    static let userFilePermissions: Int32 = 0o600
    static let userDirectoryPermissions: Int32 = 0o700
    private static let logger = TrailLogger(.daemon, "secure-file")

    static func prepareDirectory(_ directory: URL) throws {
        guard directory.isFileURL else {
            throw DaemonInfrastructureError.invalidState("state_directory_must_be_file_url")
        }

#if canImport(Darwin) || canImport(Glibc)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: userDirectoryPermissions)]
        )

        var information = stat()
        let path = directory.path
        guard lstat(path, &information) == 0 else {
            throw ioError(operation: "lstat_directory", path: path)
        }
        guard information.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw DaemonInfrastructureError.invalidState("state_directory_is_not_a_directory")
        }
        try validateOwnership(
            observedUserID: information.st_uid,
            effectiveUserID: geteuid(),
            resource: .directory
        )
        guard chmod(path, mode_t(userDirectoryPermissions)) == 0 else {
            throw ioError(operation: "chmod_directory", path: path)
        }
#else
        throw DaemonInfrastructureError.unsupportedPlatform(
            operation: "prepare_user_only_state_directory"
        )
#endif
    }

    static func writeAtomically(_ data: Data, to destination: URL) throws {
        guard destination.isFileURL else {
            throw DaemonInfrastructureError.invalidState("state_file_must_be_file_url")
        }

#if canImport(Darwin) || canImport(Glibc)
        let directory = destination.deletingLastPathComponent()
        try prepareDirectory(directory)

        let temporary = directory.appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).tmp",
            isDirectory: false
        )
        let temporaryPath = temporary.path
        let destinationPath = destination.path
        let descriptor = open(
            temporaryPath,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
            mode_t(userFilePermissions)
        )
        guard descriptor >= 0 else {
            throw ioError(operation: "open_temporary", path: temporaryPath)
        }

        var descriptorIsOpen = true
        do {
            try writeAll(data, descriptor: descriptor, path: temporaryPath)
            guard fchmod(descriptor, mode_t(userFilePermissions)) == 0 else {
                throw ioError(operation: "fchmod_temporary", path: temporaryPath)
            }
            guard fsync(descriptor) == 0 else {
                throw ioError(operation: "fsync_temporary", path: temporaryPath)
            }
            let closeResult = close(descriptor)
            descriptorIsOpen = false
            guard closeResult == 0 else {
                throw ioError(operation: "close_temporary", path: temporaryPath)
            }
        } catch {
            if descriptorIsOpen {
                closeBestEffort(
                    descriptor,
                    path: temporaryPath,
                    context: "cleanup_failed_temporary_write"
                )
            }
            unlinkBestEffort(temporaryPath, context: "cleanup_failed_temporary_write")
            throw error
        }

        guard rename(temporaryPath, destinationPath) == 0 else {
            let failure = ioError(operation: "rename_temporary", path: destinationPath)
            unlinkBestEffort(temporaryPath, context: "cleanup_failed_rename")
            throw failure
        }

        try syncDirectory(directory)
#else
        throw DaemonInfrastructureError.unsupportedPlatform(operation: "atomic_state_write")
#endif
    }

    static func readUserOnly(_ source: URL, maximumByteCount: Int) throws -> Data {
        guard source.isFileURL else {
            throw DaemonInfrastructureError.invalidState("state_file_must_be_file_url")
        }
        guard maximumByteCount > 0 else {
            throw DaemonInfrastructureError.invalidState("maximum_byte_count_must_be_positive")
        }

#if canImport(Darwin) || canImport(Glibc)
        let path = source.path
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw ioError(operation: "open_user_file", path: path)
        }

        var descriptorIsOpen = true
        do {
            var information = stat()
            guard fstat(descriptor, &information) == 0 else {
                throw ioError(operation: "fstat_user_file", path: path)
            }
            guard information.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                throw DaemonInfrastructureError.invalidState("state_file_is_not_regular")
            }
            try validateOwnership(
                observedUserID: information.st_uid,
                effectiveUserID: geteuid(),
                resource: .file
            )
            guard information.st_mode & mode_t(0o077) == 0 else {
                throw DaemonInfrastructureError.invalidState("state_file_is_not_user_only")
            }
            guard information.st_size >= 0,
                  information.st_size <= off_t(maximumByteCount)
            else {
                throw DaemonInfrastructureError.invalidState("state_file_exceeds_size_limit")
            }

            let result = try readAll(
                descriptor: descriptor,
                expectedByteCount: Int(information.st_size),
                maximumByteCount: maximumByteCount,
                path: path
            )
            let closeResult = close(descriptor)
            descriptorIsOpen = false
            guard closeResult == 0 else {
                throw ioError(operation: "close_user_file", path: path)
            }
            return result
        } catch {
            if descriptorIsOpen {
                closeBestEffort(
                    descriptor,
                    path: path,
                    context: "cleanup_failed_user_file_read"
                )
            }
            throw error
        }
#else
        throw DaemonInfrastructureError.unsupportedPlatform(operation: "read_user_only_state")
#endif
    }

#if canImport(Darwin) || canImport(Glibc)
    /// Pure ownership boundary shared by real `lstat`/`fstat` paths and security tests.
    ///
    /// Keeping the effective UID explicit makes the different-user rejection testable without
    /// requiring elevated privileges or weakening the production check against `geteuid()`.
    static func validateOwnership(
        observedUserID: uid_t,
        effectiveUserID: uid_t,
        resource: OwnedResource
    ) throws {
        guard observedUserID == effectiveUserID else {
            throw DaemonInfrastructureError.invalidState(resource.rejectionReason)
        }
    }
#endif

    static func removeIfPresent(_ file: URL) throws {
        guard file.isFileURL else {
            throw DaemonInfrastructureError.invalidState("state_file_must_be_file_url")
        }

#if canImport(Darwin) || canImport(Glibc)
        guard unlink(file.path) == 0 else {
            if errno == ENOENT { return }
            throw ioError(operation: "unlink_state_file", path: file.path)
        }
        try syncDirectory(file.deletingLastPathComponent())
#else
        throw DaemonInfrastructureError.unsupportedPlatform(operation: "remove_state_file")
#endif
    }

#if canImport(Darwin) || canImport(Glibc)
    private static func writeAll(_ data: Data, descriptor: Int32, path: String) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard var address = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count

            while remaining > 0 {
                let count = write(descriptor, address, remaining)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw ioError(operation: "write_temporary", path: path)
                }
                guard count > 0 else {
                    throw DaemonInfrastructureError.invalidState("zero_length_state_write")
                }
                remaining -= count
                address = address.advanced(by: count)
            }
        }
    }

    private static func readAll(
        descriptor: Int32,
        expectedByteCount: Int,
        maximumByteCount: Int,
        path: String
    ) throws -> Data {
        var result = Data()
        result.reserveCapacity(expectedByteCount)
        var buffer = [UInt8](repeating: 0, count: 4_096)

        while true {
            let count = buffer.withUnsafeMutableBytes { rawBuffer in
                read(descriptor, rawBuffer.baseAddress, rawBuffer.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw ioError(operation: "read_user_file", path: path)
            }
            if count == 0 { break }
            guard result.count + count <= maximumByteCount else {
                throw DaemonInfrastructureError.invalidState("state_file_exceeds_size_limit")
            }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }

    private static func ioError(operation: String, path: String) -> DaemonInfrastructureError {
        .ioFailure(operation: operation, path: path, code: errno)
    }

    private static func syncDirectory(_ directory: URL) throws {
        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw ioError(operation: "open_parent_directory", path: directory.path)
        }
        guard fsync(descriptor) == 0 else {
            let failure = ioError(operation: "fsync_parent_directory", path: directory.path)
            closeBestEffort(
                descriptor,
                path: directory.path,
                context: "cleanup_failed_directory_fsync"
            )
            throw failure
        }
        guard close(descriptor) == 0 else {
            throw ioError(operation: "close_parent_directory", path: directory.path)
        }
    }

    private static func closeBestEffort(_ descriptor: Int32, path: String, context: String) {
        guard close(descriptor) != 0 else { return }
        let code = errno
        logger.debug(
            "Best-effort close failed.",
            ["context": .private(context), "path": .private(path), "errno": .public(code)]
        )
    }

    private static func unlinkBestEffort(_ path: String, context: String) {
        guard unlink(path) != 0, errno != ENOENT else { return }
        let code = errno
        logger.debug(
            "Best-effort unlink failed.",
            ["context": .private(context), "path": .private(path), "errno": .public(code)]
        )
    }
#endif
}
