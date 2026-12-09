import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct SimulatorFeatureGateTests {
    @Test("With slim off, no action is ever refused")
    func stockDeviceGatesNothing() async throws {
        let gate = SimulatorFeatureGate(
            configuration: StaticSimulatorProfileConfiguration(
                SimulatorProfileConfig(isSlimEnabled: false)
            )
        )

        #expect(await gate.missingFeatures(for: .addMedia, udid: "SIM-A") == [])
        try await gate.requireFeatures(for: .addMedia, udid: "SIM-A")
    }

    @Test("An action whose feature is on runs")
    func anActionWithItsFeatureOnRuns() async throws {
        let gate = SimulatorFeatureGate(
            configuration: StaticSimulatorProfileConfiguration(
                SimulatorProfileConfig(
                    isSlimEnabled: true,
                    enabledFeatures: [SimulatorFeatureID("photos-library")]
                )
            )
        )

        try await gate.requireFeatures(for: .addMedia, udid: "SIM-A")
    }

    @Test("An action whose feature is off does not run, and says which and how to fix it")
    func anActionWithItsFeatureOffIsRefused() async {
        // A slim device runs with every feature off unless turned on.
        let gate = SimulatorFeatureGate(
            configuration: StaticSimulatorProfileConfiguration(
                SimulatorProfileConfig(isSlimEnabled: true)
            )
        )

        await #expect(throws: TrailError.self) {
            try await gate.requireFeatures(for: .permission("siri"), udid: "SIM-A")
        }
        do {
            try await gate.requireFeatures(for: .permission("siri"), udid: "SIM-A")
        } catch let error as TrailError {
            #expect(error.code == .simulatorFeatureDisabled)
            #expect(error.details.first { $0.key == "feature" }?.value == "siri-intelligence")
            #expect(error.details.first { $0.key == "action" }?.value == "permission:siri")
            #expect(
                error.details.first { $0.key == "remediation" }?.value
                    == "trail simulator services enable siri-intelligence --device SIM-A"
            )
            #expect(error.details.first { $0.key == "labels" }?.value.contains("siriknowledged") == true)
        } catch {
            Issue.record("expected a TrailError")
        }
    }

    @Test("Everything under minimal is refused, including what lean keeps on")
    func minimalRefusesAppFacingActionsToo() async {
        let gate = SimulatorFeatureGate(
            configuration: StaticSimulatorProfileConfiguration(
                SimulatorProfileConfig(isSlimEnabled: true)
            )
        )

        #expect(await gate.missingFeatures(for: .addMedia, udid: "SIM-A")
            == [SimulatorFeatureID("photos-library")])
        #expect(await gate.missingFeatures(for: .openUniversalLink, udid: "SIM-A")
            == [SimulatorFeatureID("universal-links")])
    }

    @Test("A feature the person turned on for this device stops the refusal")
    func anEnabledFeatureUngatesTheAction() async throws {
        var config = SimulatorProfileConfig(isSlimEnabled: true)
        config.devices["SIM-A"] = SimulatorProfileDeviceConfig(
            enabledFeatures: [SimulatorFeatureID("photos-library")]
        )
        let gate = SimulatorFeatureGate(configuration: StaticSimulatorProfileConfiguration(config))

        try await gate.requireFeatures(for: .addMedia, udid: "SIM-A")
        // Another device under the same global profile still refuses.
        #expect(await gate.missingFeatures(for: .addMedia, udid: "SIM-B")
            == [SimulatorFeatureID("photos-library")])
    }

    @Test("An action Trail has no requirement for is never gated")
    func unmappedActionsRunFreely() async throws {
        let gate = SimulatorFeatureGate(
            configuration: StaticSimulatorProfileConfiguration(
                SimulatorProfileConfig(isSlimEnabled: true)
            )
        )

        try await gate.requireFeatures(for: SimulatorAction("take-screenshot"), udid: "SIM-A")
    }

    @Test("A refusal leaves an offer behind for the Device tab to show")
    func refusalRaisesAnOffer() async {
        let configuration = RecordingProfileConfiguration(
            SimulatorProfileConfig(isSlimEnabled: true)
        )
        let gate = SimulatorFeatureGate(configuration: configuration)

        try? await gate.requireFeatures(for: .permission("siri"), udid: "SIM-A")

        let raised = await configuration.raised()
        #expect(raised.map(\.feature) == [SimulatorFeatureID("siri-intelligence")])
        #expect(raised.first?.origin == .action("permission:siri"))
    }

    @Test("What an app declares about itself becomes offers, for the features that are off")
    func applicationEvidenceBecomesOffers() async {
        let configuration = RecordingProfileConfiguration(
            SimulatorProfileConfig(isSlimEnabled: true, enabledFeatures: [SimulatorFeatureID("push")])
        )
        let gate = SimulatorFeatureGate(configuration: configuration)

        let raised = await gate.raiseApplicationNotices(
            [
                // off
                .init(feature: SimulatorFeatureID("widgets-live-activities"), evidence: "NSSupportsLiveActivities"),
                // on: nothing to offer
                .init(feature: SimulatorFeatureID("push"), evidence: "aps-environment"),
            ],
            bundleID: "br.com.example.app",
            udid: "SIM-A"
        )

        #expect(raised == [SimulatorFeatureID("widgets-live-activities")])
        #expect(await configuration.raised().first?.origin
            == .application(bundleID: "br.com.example.app", evidence: "NSSupportsLiveActivities"))
    }

    @Test("An app on a stock Simulator raises nothing")
    func applicationEvidenceIsSilentOnStock() async {
        let configuration = RecordingProfileConfiguration(
            SimulatorProfileConfig(isSlimEnabled: false)
        )
        let gate = SimulatorFeatureGate(configuration: configuration)

        let raised = await gate.raiseApplicationNotices(
            [.init(feature: SimulatorFeatureID("widgets-live-activities"), evidence: "NSSupportsLiveActivities")],
            bundleID: "br.com.example.app",
            udid: "SIM-A"
        )

        #expect(raised.isEmpty)
        #expect(await configuration.raised().isEmpty)
    }

    @Test("The requirement map is the one place that says what an action needs")
    func requirementMapIsTheSingleSource() {
        let map = SimulatorFeatureRequirementMap.standard

        #expect(map.features(for: .openUniversalLink) == [SimulatorFeatureID("universal-links")])
        #expect(map.features(for: .permission("photos")) == [SimulatorFeatureID("photos-library")])
        #expect(map.features(for: SimulatorAction("nothing-like-this")) == [])
    }

    @Test("Every feature the map names is one the catalog has")
    func everyRequiredFeatureExists() throws {
        let catalog = try SimulatorFeatureCatalog.bundled()
        let map = SimulatorFeatureRequirementMap.standard

        for action in map.actions {
            for feature in map.features(for: action) {
                #expect(catalog.feature(feature) != nil, "\(action) names \(feature)")
            }
        }
    }

    @Test("Only a web link is a universal link; a custom scheme always reaches its app")
    func onlyWebLinksAreGated() {
        #expect(IOSSimulatorApplicationProvider.isWebLink(URL(string: "https://example.com")!))
        #expect(IOSSimulatorApplicationProvider.isWebLink(URL(string: "HTTP://example.com")!))
        #expect(!IOSSimulatorApplicationProvider.isWebLink(URL(string: "myapp://checkin")!))
        #expect(!IOSSimulatorApplicationProvider.isWebLink(URL(string: "prefs:root=General")!))
    }
}

/// A read-only profile that remembers the offers it was asked to raise.
private actor RecordingProfileConfiguration: SimulatorProfileConfiguring {
    private let config: SimulatorProfileConfig
    private var notices: [SimulatorFeatureNotice] = []

    init(_ config: SimulatorProfileConfig) {
        self.config = config
    }

    func raised() -> [SimulatorFeatureNotice] { notices }

    func configuration() async -> SimulatorProfileConfig { config }

    func settings(forDevice udid: String) async -> SimulatorProfileSettings {
        config.settings(forDevice: udid)
    }

    func notices(forDevice _: String) async -> [SimulatorFeatureNotice] { notices }

    func setFeature(
        _: SimulatorFeatureID,
        enabled _: Bool,
        reason _: String,
        forDevice udid: String
    ) async throws -> SimulatorProfileSettings {
        config.settings(forDevice: udid)
    }

    func setSlim(enabled _: Bool, forDevice _: String?) async throws -> SimulatorProfileConfig {
        config
    }

    func setDeviceFeatures(
        slim _: Bool,
        enabled _: Set<SimulatorFeatureID>,
        reason _: String,
        forDevice udid: String
    ) async throws -> SimulatorProfileSettings {
        config.settings(forDevice: udid)
    }

    func resetDevice(_ udid: String) async throws -> SimulatorProfileSettings {
        config.settings(forDevice: udid)
    }

    func raiseNotice(_ notice: SimulatorFeatureNotice, forDevice _: String) async throws {
        guard !notices.contains(where: { $0.feature == notice.feature }) else { return }
        notices.append(notice)
    }

    func clearNotice(feature: SimulatorFeatureID, forDevice _: String) async throws {
        notices.removeAll { $0.feature == feature }
    }
}
