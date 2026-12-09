import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import TrailCoreAPI

/// What every REST wire checks on a response, whichever generated client carries it: the protocol
/// header, the metadata, a perception projection, and how a transport error becomes a client error.
protocol WireResponseValidating {
    var requestedProtocol: TrailProtocolVersion { get }
}

extension WireResponseValidating {
    @discardableResult
    func validateProtocolHeader(_ value: String?) throws -> TrailProtocolVersion {
        guard let value else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon response omitted the protocol version header."
            )
        }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let major = UInt16(parts[0]),
              let minor = UInt16(parts[1]),
              TrailProtocolVersion(major: major, minor: minor) == requestedProtocol
        else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon selected an incompatible protocol version.",
                details: [
                    .init(key: "requested", value: requestedProtocol.description),
                    .init(key: "received", value: value),
                ]
            )
        }
        return TrailProtocolVersion(major: major, minor: minor)
    }

    func validateMetadata(_ metadata: ResponseMetadata) throws {
        guard metadata.protocolVersion == requestedProtocol else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon response metadata selected an incompatible protocol version.",
                details: [
                    .init(key: "requested", value: requestedProtocol.description),
                    .init(key: "received", value: metadata.protocolVersion.description),
                ]
            )
        }
    }

    func protocolMetadataMismatch(
        header: TrailProtocolVersion,
        metadata: TrailProtocolVersion
    ) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon output metadata disagrees with its protocol header.",
            details: [
                .init(key: "header", value: header.description),
                .init(key: "metadata", value: metadata.description),
            ]
        )
    }

    /// The daemon must answer with the element-shape contract the request selected; an omitted
    /// request projection selects the canonical tree.
    func validatePerceptionProjection(
        _ snapshot: PerceptionSnapshot?,
        requested: Components.Schemas.PerceptionProjection?
    ) throws {
        guard let snapshot else { return }
        let expected: PerceptionProjection = switch requested ?? .canonical {
        case .canonical: .canonical
        case .agent: .agent
        }
        guard snapshot.projection == expected else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon returned perception in a different projection.",
                details: [
                    .init(key: "requested", value: expected.rawValue),
                    .init(key: "received", value: snapshot.projection.rawValue),
                ]
            )
        }
    }

    func normalize(_ error: any Error) -> TrailClientError {
        if let error = error as? TrailClientError {
            return error
        }
        if error is CancellationError {
            return TrailClientError(code: .cancelled, message: "The client operation was cancelled.")
        }
        if let urlError = error as? URLError,
           urlError.code == .userAuthenticationRequired
        {
            return TrailClientError(
                code: .unauthenticated,
                message: "The daemon rejected the current credential."
            )
        }
        return TrailClientError(
            code: .daemonUnavailable,
            message: "The Trail daemon could not be reached.",
            retryable: true,
            causes: [.internal]
        )
    }
}
