import Foundation
import HTTPTypes
import OpenAPIRuntime
import TrailRuntime

enum DaemonWireHeaders {
    static let protocolVersion = HTTPField.Name("X-Trail-Protocol-Version")!
    /// The client's display name, UTF-8 percent-encoded. Optional; a value that does
    /// not decode is ignored, never an error: the name is only shown, never trusted.
    static let clientName = HTTPField.Name("X-Trail-Client-Name")!
    /// `true` when the person confirmed the operation. Anything else, or absent, is not confirmed.
    static let confirm = HTTPField.Name("Trail-Confirm")!

    /// The name the daemon shows for the client of a request (or WebSocket upgrade). Through Trail
    /// Remote's listener the daemon names the client itself, as it does its kind: the name the
    /// device paired with, kept in its pairing record and shown on the Mac when it was approved
    /// ("Ada's iPhone"), whatever the header says now. No usable name there: none (the UI says
    /// the kind). Else the sanitized header, if any.
    static func clientName(in request: HTTPRequest) -> String? {
        if let caller = DaemonRemoteRequest.caller {
            return caller.client.flatMap { SessionClientName.sanitized($0.deviceName) }
        }
        guard let encoded = request.headerFields[clientName] else { return nil }
        return SessionClientName.sanitized(encoded.removingPercentEncoding)
    }
}

enum DaemonWireRequestContext {
    @TaskLocal static var correlationID: String?
    @TaskLocal static var selectedProtocolVersion: ProtocolVersion?
    /// `X-Trail-Client-Name` of the REST request being handled; owners opened for it carry it.
    @TaskLocal static var clientName: String?
}

protocol DaemonCorrelationIDGenerating: Sendable {
    func makeCorrelationID() -> String
}

struct UUIDDaemonCorrelationIDGenerator: DaemonCorrelationIDGenerating {
    func makeCorrelationID() -> String {
        "corr-\(UUID().uuidString.lowercased())"
    }
}

enum DaemonWireProtocol {
    static let current = ProtocolVersion.current
    static let currentText = text(for: current)

    static func negotiate(_ requestedText: String?) throws -> ProtocolVersion {
        guard let requestedText else {
            throw TrailError(
                code: .invalidArgument,
                message: "The protocol version header is required.",
                details: [.init(key: "field", value: "X-Trail-Protocol-Version")]
            )
        }

        let parts = requestedText.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              let major = UInt16(parts[0]),
              let minor = UInt16(parts[1])
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The protocol version header is invalid.",
                details: [.init(key: "field", value: "X-Trail-Protocol-Version")]
            )
        }

        guard ProtocolVersion(major: major, minor: minor) == current else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The requested protocol version is not supported.",
                details: [
                    .init(key: "requested", value: requestedText),
                    .init(key: "supported", value: currentText),
                ]
            )
        }

        return current
    }

    static func text(for version: ProtocolVersion) -> String {
        "\(version.major).\(version.minor)"
    }
}
