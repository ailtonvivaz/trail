import Foundation

/// Set for the duration of a request that came through the remote listener: which paired client
/// sent it, or none (a device that is pairing has no certificate yet). Nil on the loopback
/// listener. `RemoteRequestGuard` decides what a remote request may do; handlers check it too.
enum DaemonRemoteRequest {
    struct Caller: Sendable {
        let client: RemoteClientRecord?
        let sourceAddress: String?
    }

    @TaskLocal static var caller: Caller?
}
