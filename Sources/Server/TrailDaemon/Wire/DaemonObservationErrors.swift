import Foundation
import TrailRuntime

/// The protocol version as `/v0/observations` writes it (`{"major":1,"minor":74}`).
struct DaemonObservationVersion: Codable, Hashable, Sendable {
    let major: Int
    let minor: Int
}

func validateObservationIdentity(_ value: String, field: String) throws {
    guard !value.isEmpty,
          value.utf8.count <= 1_024,
          value == value.trimmingCharacters(in: .whitespacesAndNewlines)
    else { throw observationProtocolFailure(field) }
}

func observationProtocolFailure(_ field: String) -> TrailError {
    TrailError(
        code: .protocolMismatch,
        message: "The observation request is invalid.",
        details: [.init(key: "field", value: field)]
    )
}

/// The error a client may see for an observation that failed: a `TrailError` as is, anything else
/// reduced to a generic failure so internal details never leave the daemon.
func observationPublicError(_ error: any Error) -> TrailError {
    if let error = error as? TrailError { return error }
    if error is CancellationError {
        return TrailError(code: .cancelled, message: "The observation was cancelled.")
    }
    return TrailError(code: .internal, message: "The daemon could not stream observations.")
}
