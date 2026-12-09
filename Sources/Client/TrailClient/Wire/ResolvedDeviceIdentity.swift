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
