import Foundation
import TrailRuntime

/// Stops an action that would quietly do nothing, and turns it into a question.
///
/// A Simulator running lean has services off. An action that needs one of them would not fail —
/// it would succeed and change nothing, and the app under test would look buggy. So the action
/// does not run: the person is told which feature is off, what it affects, and how to turn it on. Trail never turns it on by itself.
///
/// The question is asked against the profile the person configured, not against the guest: that
/// is what they would change, and it answers without crossing into the device.
public struct SimulatorFeatureGate: Sendable {
    private let configuration: any SimulatorProfileConfiguring
    private let catalog: SimulatorFeatureCatalog?
    private let requirements: SimulatorFeatureRequirementMap

    public init(
        configuration: any SimulatorProfileConfiguring,
        catalog: SimulatorFeatureCatalog? = try? .bundled(),
        requirements: SimulatorFeatureRequirementMap = .standard
    ) {
        self.configuration = configuration
        self.catalog = catalog
        self.requirements = requirements
    }

    /// Features this action needs that this device has turned off, in catalog order.
    public func missingFeatures(
        for action: SimulatorAction,
        udid: String
    ) async -> [SimulatorFeatureID] {
        let required = requirements.features(for: action)
        guard !required.isEmpty, let catalog else { return [] }
        let settings = await configuration.settings(forDevice: udid)
        guard settings.isSlimEnabled else { return [] }
        let off = Set(catalog.resolve(settings.request).disabledFeatures)
        return required.filter(off.contains)
    }

    /// Throws before the action runs when a feature it needs is off, and records the offer so
    /// the Device tab and the next answer can carry it.
    public func requireFeatures(for action: SimulatorAction, udid: String) async throws {
        let missing = await missingFeatures(for: action, udid: udid)
        guard let feature = missing.first else { return }

        for missed in missing {
            do {
                try await configuration.raiseNotice(
                    SimulatorFeatureNotice(feature: missed, origin: .action(action.rawValue)),
                    forDevice: udid
                )
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Could not record the offer to turn \(missed, privacy: .private) on for \(udid, privacy: .id); the action is refused either way. cause=\(error: error)"
                )
            }
        }

        throw Self.featureDisabled(
            feature: feature,
            alsoMissing: Array(missing.dropFirst()),
            action: action,
            udid: udid,
            labels: catalog?.feature(feature)?.labels ?? []
        )
    }

    /// Turns what an app declares about itself into offers, for the features this device has
    /// turned off. Nothing changes until the person answers one.
    @discardableResult
    public func raiseApplicationNotices(
        _ evidence: [SimulatorAppFeatureEvidence],
        bundleID: String,
        udid: String
    ) async -> [SimulatorFeatureID] {
        guard !evidence.isEmpty, let catalog else { return [] }
        let settings = await configuration.settings(forDevice: udid)
        guard settings.isSlimEnabled else { return [] }
        let off = Set(catalog.resolve(settings.request).disabledFeatures)

        var raised: [SimulatorFeatureID] = []
        for item in evidence where off.contains(item.feature) {
            do {
                try await configuration.raiseNotice(
                    SimulatorFeatureNotice(
                        feature: item.feature,
                        origin: .application(bundleID: bundleID, evidence: item.evidence)
                    ),
                    forDevice: udid
                )
                raised.append(item.feature)
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Could not record that \(bundleID, privacy: .hash) looks like it uses \(item.feature, privacy: .private); cause=\(error: error)"
                )
            }
        }
        if !raised.isEmpty {
            IOSSimulatorLog.runtime.notice(
                "\(bundleID, privacy: .hash) looks like it uses \(raised.count, privacy: .public) service(s) this Simulator has turned off; offering to turn them on."
            )
        }
        return raised
    }

    static func featureDisabled(
        feature: SimulatorFeatureID,
        alsoMissing: [SimulatorFeatureID],
        action: SimulatorAction,
        udid: String,
        labels: [String]
    ) -> TrailError {
        var details: [TrailErrorDetail] = [
            .init(key: "feature", value: feature.rawValue),
            .init(key: "action", value: action.rawValue),
            .init(key: "deviceUdid", value: udid),
            .init(key: "labels", value: labels.joined(separator: ",")),
            .init(
                key: "remediation",
                value: "trail simulator services enable \(feature.rawValue) --device \(udid)"
            ),
        ]
        if !alsoMissing.isEmpty {
            details.append(
                .init(
                    key: "alsoMissing",
                    value: alsoMissing.map(\.rawValue).joined(separator: ",")
                )
            )
        }
        return TrailError(
            code: .simulatorFeatureDisabled,
            message: "This Simulator runs with \(feature.rawValue) turned off, so the action was not run.",
            details: details
        )
    }
}
