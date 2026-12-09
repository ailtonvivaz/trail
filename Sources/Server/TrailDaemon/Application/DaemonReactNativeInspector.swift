import Foundation
import TrailRuntime
import TrailTools

/// What every inspector read needs first: the app's target on a reachable Metro, or the reason
/// there is none.
enum DaemonReactNativeInspector {
    typealias Locate = @Sendable (_ applicationID: String) async throws -> ReactNativeInspectorLocator.Located
    typealias Connect = @Sendable (MetroTarget, MetroEndpoint) async throws -> any CDPSession

    static let connect: Connect = { target, endpoint in
        try CDPConnection.open(target: target, origin: endpoint.origin)
    }

    static func connected(applicationID: String, locate: Locate) async throws -> (MetroTarget, MetroEndpoint) {
        let located = try await locate(applicationID)
        if located.status.state == .displaced {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Another debugger took this app's JavaScript; reconnect to read it again.",
                details: [
                    .init(key: "applicationId", value: applicationID),
                    .init(key: "reactNativeState", value: located.status.state.rawValue),
                    .init(key: "reason", value: "inspector_displaced"),
                ]
            )
        }
        guard located.status.state == .connected, let target = located.target, let metro = located.status.metro else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The app's JavaScript cannot be read: no React Native inspector is reachable for it.",
                details: [
                    .init(key: "applicationId", value: applicationID),
                    .init(key: "reactNativeState", value: located.status.state.rawValue),
                ]
            )
        }
        return (target, metro)
    }
}
