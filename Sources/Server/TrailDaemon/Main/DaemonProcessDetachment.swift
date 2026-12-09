import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum DaemonProcessDetachment {
    static func detachIfManaged(_ managed: Bool) throws {
        guard managed else { return }
#if canImport(Darwin) || canImport(Glibc)
        // The launcher may already have requested a new session through posix_spawn. Treat
        // detachment as idempotent instead of failing with EPERM when traild is its leader.
        if getsid(0) == getpid() { return }
        guard setsid() >= 0 else {
            throw DaemonInfrastructureError.ioFailure(
                operation: "setsid",
                path: "traild",
                code: errno
            )
        }
#else
        throw DaemonInfrastructureError.unsupportedPlatform(operation: "managed_daemon_detach")
#endif
    }
}
