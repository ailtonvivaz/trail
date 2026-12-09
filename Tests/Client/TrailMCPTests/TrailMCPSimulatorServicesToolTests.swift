import Foundation
import MCP
import Testing
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP Simulator services tool")
struct TrailMCPSimulatorServicesToolTests {
    @Test("The tool tells the agent to ask the person before turning a service on")
    func descriptionCarriesTheRule() throws {
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: .init()),
                environmentDeviceID: "ios:one"
            ).named("set_simulator_services")
        )
        let reading = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: .init()),
                environmentDeviceID: "ios:one"
            ).named("get_simulator_services")
        )

        let description = try #require(definition.tool.description)
        #expect(description.contains("Ask the person before turning anything on or off"))
        let readingDescription = try #require(reading.tool.description)
        #expect(readingDescription.contains("simulator_feature_disabled"))
        #expect(readingDescription.contains("only after the person says yes"))
    }

    @Test("Reading the catalog needs no device")
    func catalogNeedsNoDevice() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.simulatorProfileCatalog = { Self.catalog }
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: nil
            ).routed
        )

        let result = try await definition.handler(["operation": "catalog"])

        #expect(text(of: result).contains("Catalog v1: 2 features."))
    }

    @Test("Reading a profile answers for the device, and names what is waiting on the person")
    func getReportsPendingOffers() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.simulatorProfile = { _, _ in Self.profileWithNotice }
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: "ios:one"
            ).routed
        )

        let result = try await definition.handler(["operation": "get"])

        let summary = text(of: result)
        #expect(summary.contains("Trail slims Simulators."))
        #expect(summary.contains("ios:one is slim"))
        #expect(summary.contains("Waiting on the person: photos-library."))
    }

    @Test("Enabling carries the feature and a reason the person can be held to")
    func enablePassesTheDecision() async throws {
        let recorder = ChangeRecorder()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.changeSimulatorProfile = { change, deviceID in
            await recorder.record(change, deviceID)
            return Self.profile
        }
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: "ios:one"
            ).routed
        )

        let result = try await definition.handler([
            "operation": "enable",
            "feature": "photos-library",
            "reason": "the person said yes to the add-media offer",
        ])

        #expect(text(of: result).contains("photos-library is now on on ios:one."))
        let recorded = await recorder.changes()
        #expect(recorded.count == 1)
        guard case let .enableFeature(feature, reason) = recorded[0].0 else {
            Issue.record("expected an enableFeature change")
            return
        }
        #expect(feature == "photos-library")
        #expect(reason == "the person said yes to the add-media offer")
        #expect(recorded[0].1 == "ios:one")
    }

    @Test("Enabling without naming a feature is refused before anything happens")
    func enableNeedsAFeature() async throws {
        let recorder = ChangeRecorder()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.changeSimulatorProfile = { change, deviceID in
            await recorder.record(change, deviceID)
            return Self.profile
        }
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: "ios:one"
            ).routed
        )

        await #expect(throws: (any Error).self) {
            _ = try await definition.handler(["operation": "enable"])
        }
        #expect(await recorder.changes().isEmpty)
    }

    @Test("Slimming now and putting everything back are separate, explicit operations")
    func liveOperationsAreExplicit() async throws {
        let recorder = ChangeRecorder()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.changeSimulatorProfile = { change, deviceID in
            await recorder.record(change, deviceID)
            return Self.profile
        }
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: "ios:one"
            ).routed
        )

        _ = try await definition.handler(["operation": "slim_now"])
        _ = try await definition.handler(["operation": "restore_stock"])
        _ = try await definition.handler(["operation": "reset"])

        let kinds = await recorder.changes().map(\.0)
        #expect(kinds.count == 3)
        if case .slimNow = kinds[0] {} else { Issue.record("expected slimNow") }
        if case .restoreStock = kinds[1] {} else { Issue.record("expected restoreStock") }
        if case .resetDevice = kinds[2] {} else { Issue.record("expected resetDevice") }
    }

    @Test("Clearing Apple's widgets is asked for, and only ever by the person")
    func homeLayoutOperationsAreExplicit() async throws {
        let recorder = ChangeRecorder()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.changeSimulatorProfile = { change, deviceID in
            await recorder.record(change, deviceID)
            return Self.profile
        }
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: "ios:one"
            ).named("restore_simulator_services")
        )

        let cleared = try await definition.handler(["operation": "clear_apple_widgets"])
        _ = try await definition.handler(["operation": "restore_home_layout"])

        #expect(text(of: cleared).contains("next boot"))
        let kinds = await recorder.changes().map(\.0)
        #expect(kinds.count == 2)
        if case .clearAppleWidgets = kinds[0] {} else { Issue.record("expected clearAppleWidgets") }
        if case .restoreHomeLayout = kinds[1] {} else { Issue.record("expected restoreHomeLayout") }
        let description = try #require(definition.tool.description)
        #expect(description.contains("only after they say yes"))
    }

    @Test("Reading a profile names the Apple widgets on the home screen")
    func getReportsAppleWidgets() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.simulatorProfile = { _, _ in
            TrailSimulatorProfile(
                slimEnabled: true,
                deviceID: "ios:one",
                settings: nil,
                state: nil,
                notices: [],
                homeLayout: TrailSimulatorHomeLayout(appleWidgets: 7, pending: nil, canRestore: false)
            )
        }
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: "ios:one"
            ).routed
        )

        let result = try await definition.handler(["operation": "get"])

        #expect(text(of: result).contains("7 Apple widget(s) on the home screen"))
    }

    @Test("A measurement reads in processes and megabytes")
    func measureSummarizesTheCost() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.measureSimulatorProfile = { deviceID, _ in
            TrailSimulatorMeasurement(
                deviceID: deviceID,
                booted: true,
                processCount: 112,
                physicalFootprintBytes: 3_221_225_472,
                heaviest: [],
                hostLoadAverage1m: 4.2,
                hostSwapUsedBytes: 0
            )
        }
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: "ios:one"
            ).routed
        )

        let result = try await definition.handler(["operation": "measure", "topCount": 3])

        #expect(text(of: result).contains("ios:one: 112 processes, 3072 MB."))
    }

    @Test("An argument the operation does not take is refused")
    func unknownArgumentsAreRefused() async throws {
        let definition = try #require(
            SimulatorServicesTool.definitions(
                client: FakeTrailMCPClient(handlers: .init()),
                environmentDeviceID: "ios:one"
            ).routed
        )

        await #expect(throws: (any Error).self) {
            _ = try await definition.handler(["operation": "slim_now", "feature": "push"])
        }
    }

    // MARK: - Helpers

    private func text(of result: CallTool.Result) -> String {
        result.content.compactMap {
            if case let .text(value) = $0 { return value.text }
            return nil
        }.joined(separator: "\n")
    }

    private static let catalog = TrailSimulatorProfileCatalog(
        version: 1,
        validatedRuntimeBuilds: ["24B114"],
        features: [
            .init(id: "photos-library", group: "media", requires: [], labels: ["com.apple.assetsd"]),
            .init(id: "push", group: "notifications", requires: [], labels: ["com.apple.apsd"]),
        ]
    )

    private static let profile = TrailSimulatorProfile(
        slimEnabled: true,
        deviceID: "ios:one",
        settings: nil,
        state: nil,
        notices: []
    )

    private static let profileWithNotice = TrailSimulatorProfile(
        slimEnabled: true,
        deviceID: "ios:one",
        settings: .init(
            slimEnabled: true,
            enabledFeatures: [],
            disabledFeatures: [],
            keepLabels: []
        ),
        state: .init(
            condition: .slim,
            phase: .boot,
            desiredDisabled: [],
            effectiveDisabled: ["com.apple.newsd"],
            lost: [],
            runningButDisabled: [],
            missingInRuntime: [],
            liveEnabledFeatures: [],
            catalogVersion: 1,
            runtimeBuild: "24B114"
        ),
        notices: [
            .init(
                feature: "photos-library",
                origin: .action,
                bundleID: nil,
                evidence: "add-media",
                raisedAt: Date(timeIntervalSince1970: 1_790_000_000)
            ),
        ]
    )
}

private actor ChangeRecorder {
    private var recorded: [(TrailSimulatorProfileChange, String?)] = []

    func record(_ change: TrailSimulatorProfileChange, _ deviceID: String?) {
        recorded.append((change, deviceID))
    }

    func changes() -> [(TrailSimulatorProfileChange, String?)] { recorded }
}
