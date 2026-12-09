import Foundation
import TrailAPITypes

/// The screen trees, read by the daemon while observed: one read per shared observation whatever
/// the number of subscribers with the same parameters. A device that is off, an application not
/// in the foreground or a provider without the tree is an unavailable reading, not the stream's
/// end.
///
/// Parameters are normalized here (defaults left out, layers in declaration order, the interval
/// clamped) so callers that ask for the same tree share the daemon's read.
public extension TrailObservationTopic where Value == TrailObservedReading<PerceptionSnapshot> {
    /// The canonical perception snapshot of `applicationID` (`POST /v0/perception-snapshots`).
    /// `intervalMilliseconds` is the daemon's pause after each read, clamped to 250...2000;
    /// `nil` is the fastest, 250.
    static func perception(
        deviceID: String,
        applicationID: String,
        intervalMilliseconds: Int? = nil
    ) -> TrailObservationTopic<TrailObservedReading<PerceptionSnapshot>> {
        var parameters = ["applicationId": applicationID]
        TrailTreeTopicParameters.addInterval(intervalMilliseconds, to: &parameters)
        return reading(
            name: "perception",
            deviceID: deviceID,
            parameters: parameters,
            wire: Components.Schemas.PerceptionSnapshotResponse.self
        ) { try GeneratedModelMapper.perceptionSnapshot($0) }
    }
}

public extension TrailObservationTopic where Value == TrailObservedReading<AccessibilityTreeResult> {
    /// The canonical accessibility tree (`POST /v0/accessibility-trees`), with the same options
    /// as `TrailClient.captureAccessibilityTree`. `intervalMilliseconds` as for `perception`.
    static func accessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail = .standard,
        applicationID: String? = nil,
        include: Set<AccessibilityTreeLayer> = [],
        intervalMilliseconds: Int? = nil
    ) -> TrailObservationTopic<TrailObservedReading<AccessibilityTreeResult>> {
        var parameters: [String: String] = [:]
        if detail != .standard { parameters["detail"] = detail.rawValue }
        if let applicationID { parameters["applicationId"] = applicationID }
        if !include.isEmpty {
            parameters["include"] = AccessibilityTreeLayer.allCases
                .filter(include.contains)
                .map(\.rawValue)
                .joined(separator: ",")
        }
        TrailTreeTopicParameters.addInterval(intervalMilliseconds, to: &parameters)
        return reading(
            name: "accessibilityTree",
            deviceID: deviceID,
            parameters: parameters,
            wire: Components.Schemas.AccessibilityTreeResponse.self
        ) { try GeneratedModelMapper.accessibilityTree($0) }
    }
}

enum TrailTreeTopicParameters {
    static let defaultIntervalMilliseconds = 250
    static let intervalMilliseconds = 250...2_000

    /// Adds `intervalMs` unless it is the default once clamped, so equal reads share one key.
    static func addInterval(_ requested: Int?, to parameters: inout [String: String]) {
        guard let requested else { return }
        let clamped = min(max(requested, intervalMilliseconds.lowerBound), intervalMilliseconds.upperBound)
        guard clamped != defaultIntervalMilliseconds else { return }
        parameters["intervalMs"] = String(clamped)
    }
}
