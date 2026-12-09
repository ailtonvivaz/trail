import Foundation

enum DaemonInfrastructureError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidState(String)
    case invalidRegistry(String)
    case ioFailure(operation: String, path: String, code: Int32)
    case lockAlreadyHeld(path: String)
    case processIdentityUnavailable(processID: Int32, reason: String)
    case unsupportedPlatform(operation: String)

    var description: String {
        switch self {
        case let .invalidState(reason):
            "Invalid daemon state: \(reason)"
        case let .invalidRegistry(reason):
            "Invalid daemon registry: \(reason)"
        case let .ioFailure(operation, path, code):
            "Daemon state I/O failed during \(operation) for \(path) (errno \(code))."
        case let .lockAlreadyHeld(path):
            "The daemon interprocess lock is already held: \(path)"
        case let .processIdentityUnavailable(processID, reason):
            "Could not prove the start identity of process \(processID): \(reason)"
        case let .unsupportedPlatform(operation):
            "The host does not support daemon infrastructure operation: \(operation)"
        }
    }
}
