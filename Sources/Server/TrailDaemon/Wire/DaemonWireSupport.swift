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
    /// The loopback listener: app, command line and daemon ship together.
    static let localVersions = current...current
    /// The remote listener: Trail Remote may be older than this Mac.
    static let remoteVersions = ProtocolVersion.minimum...current

    /// The version a connection speaks: the one it asked for, when `accepted` has it.
    static func negotiate(
        _ requestedText: String?,
        accepting accepted: ClosedRange<ProtocolVersion> = localVersions
    ) throws -> ProtocolVersion {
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

        let requested = ProtocolVersion(major: major, minor: minor)
        guard accepted.contains(requested) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The requested protocol version is not supported.",
                details: [
                    .init(key: "requested", value: requestedText),
                    .init(key: "supported", value: text(for: accepted.upperBound)),
                    .init(key: "minimum", value: text(for: accepted.lowerBound)),
                ]
            )
        }

        return requested
    }

    /// A channel's own check of the version its upgrade negotiated.
    static func requireSpoken(_ version: ProtocolVersion, by channel: String) throws {
        guard remoteVersions.contains(version) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "\(channel) speaks another Trail protocol."
            )
        }
    }

    static func text(for version: ProtocolVersion) -> String {
        "\(version.major).\(version.minor)"
    }
}
