import Foundation

/// A request may carry a daemon-resolved selector (`@started`, name, reference, or platform),
/// while every successful response carries the selected device's canonical identity.
func validateResolvedDeviceID(_ deviceID: String, context: String) throws {
    guard !deviceID.isEmpty,
          deviceID.utf8.count <= 1_024,
          deviceID == deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
    else {
        throw TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned an invalid resolved device identity.",
            details: [.init(key: "context", value: context)]
        )
    }
}

/// Only a default binds. Preserve an explicit target for this call alone.
package func sessionDeviceSelector(
    explicit: String?, environment: String?, clientInstanceID: String?, parameter: String
) throws -> String {
    if let explicit {
        guard !explicit.isEmpty else {
            throw TrailClientError(code: .invalidArgument, message: "\(parameter) must not be empty.")
        }
        return explicit
    }
    let selector = environment ?? "@started"
    guard !selector.isEmpty else {
        throw TrailClientError(code: .invalidArgument, message: "TRAIL_DEVICE must not be empty.")
    }
    guard let clientInstanceID else { return selector }
    return "@session:\(clientInstanceID):\(selector)"
}
