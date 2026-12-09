import Foundation
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail Simulator CLI")
struct TrailSimulatorCommandTests {
    @Test("Every Simulator services operation has its own command")
    func commandSurface() async throws {
        let list = try await TrailCommand.asyncParseAsRoot([
            "simulator", "services", "list", "--device", "ios:one", "--json",
        ])
        let parsedList = try #require(list as? ServicesListCommand)
        #expect(parsedList.device == "ios:one")
        #expect(parsedList.json)

        let enable = try await TrailCommand.asyncParseAsRoot([
            "simulator", "services", "enable", "photos-library", "--reason", "action:addmedia",
        ])
        let parsedEnable = try #require(enable as? ServicesEnableCommand)
        #expect(parsedEnable.feature == "photos-library")
        #expect(parsedEnable.reason == "action:addmedia")

        #expect(try await TrailCommand.asyncParseAsRoot(
            ["simulator", "services", "disable", "widgets-live-activities"]
        ) is ServicesDisableCommand)
        #expect(try await TrailCommand.asyncParseAsRoot(["simulator", "services", "reset"])
            is ServicesResetCommand)
        #expect(try await TrailCommand.asyncParseAsRoot(["simulator", "services", "on"])
            is ServicesOnCommand)
        #expect(try await TrailCommand.asyncParseAsRoot(["simulator", "services", "off"])
            is ServicesOffCommand)
        #expect(try await TrailCommand.asyncParseAsRoot(["simulator", "slim-now"])
            is SlimNowCommand)
        #expect(try await TrailCommand.asyncParseAsRoot(["simulator", "services", "clear-widgets"])
            is ServicesClearWidgetsCommand)
        #expect(try await TrailCommand.asyncParseAsRoot(["simulator", "services", "restore-home"])
            is ServicesRestoreHomeCommand)
        #expect(try await TrailCommand.asyncParseAsRoot(["simulator", "measure", "--top", "5"])
            is MeasureCommand)
    }

    @Test("The listing names the profile, what is actually running and what is off")
    func listingReadsLikeAnAnswer() {
        let text = SimulatorProfileText.list(
            catalog: Self.catalog,
            profile: Self.profile(
                state: Self.state(condition: .slim, phase: .boot, effectiveDisabled: 126)
            )
        )

        #expect(text.contains("Simulators: slim, catalog v1"))
        #expect(text.contains("Device ios:one:"))
        #expect(text.contains("running: slim (boot)"))
        #expect(text.contains("services off: 126"))
        #expect(text.contains("[off] widgets-live-activities"))
        #expect(text.contains("[on ] photos-library"))
    }

    @Test("Naming an app groups the services by what its bundle declares")
    func listingGroupsByTheApp() {
        let profile = TrailSimulatorProfile(
            slimEnabled: true,
            deviceID: "ios:one",
            settings: .init(slimEnabled: true, enabledFeatures: [], disabledFeatures: [], keepLabels: []),
            state: nil,
            notices: [],
            application: .init(
                bundleID: "com.example.app",
                features: [.init(feature: "widgets-live-activities", evidence: "com.apple.widgetkit-extension")]
            )
        )

        let text = SimulatorProfileText.list(catalog: Self.catalog, profile: profile)

        #expect(text.contains("com.example.app declares:\n  [off] widgets-live-activities  (1 services)  declares com.apple.widgetkit-extension"))
        #expect(text.contains("com.example.app may use (nothing in the bundle says):\n  [off] photos-library"))
    }

    @Test("Apple's widgets say what they hold, and a waiting change says how to take it back")
    func homeLayoutTextNamesTheSaving() {
        let counted = SimulatorProfileText.homeLayoutText(
            .init(appleWidgets: 9, pending: nil, canRestore: false, appleWidgetsFootprintBytes: 400 * 1_048_576)
        )
        let waiting = SimulatorProfileText.homeLayoutText(
            .init(appleWidgets: 9, pending: .clearAppleWidgets, canRestore: false)
        )

        #expect(counted?.contains("9 Apple widgets, holding 400 MB now") == true)
        #expect(waiting?.contains("trail simulator services cancel-home") == true)
    }

    @Test("A feature someone turned on says who and why")
    func listingNamesWhoTurnedWhatOn() {
        let state = Self.state(
            condition: .slim,
            phase: .live,
            effectiveDisabled: 10,
            liveEnabled: [
                .init(
                    feature: "photos-library",
                    reason: "action:addmedia",
                    decidedAt: Date(timeIntervalSince1970: 1_790_000_000)
                ),
            ]
        )

        let text = SimulatorProfileText.list(
            catalog: Self.catalog,
            profile: Self.profile(state: state)
        )

        #expect(text.contains("photos-library: on, because action:addmedia"))
    }

    @Test("A profile that did not take is never printed as slim")
    func listingShowsWhatTheGuestRefused() {
        let state = Self.state(
            condition: .ineffective,
            phase: .boot,
            effectiveDisabled: 100,
            lost: ["com.apple.companionappd"],
            runningButDisabled: ["com.apple.siriknowledged"]
        )

        let text = SimulatorProfileText.list(
            catalog: Self.catalog,
            profile: Self.profile(state: state)
        )

        #expect(text.contains("running: ineffective"))
        #expect(text.contains("not honored by the guest: com.apple.companionappd"))
        #expect(text.contains("disabled but still alive: com.apple.siriknowledged"))
    }

    @Test("A pending offer prints what to run to accept it")
    func listingPrintsTheOffer() {
        let profile = Self.profile(
            state: nil,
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

        let text = SimulatorProfileText.list(catalog: Self.catalog, profile: profile)

        #expect(text.contains("add-media did not run"))
        #expect(text.contains("trail simulator services enable photos-library"))
    }

    @Test("An app's offer names the app and what in it said so")
    func listingPrintsAnApplicationOffer() {
        let notice = TrailSimulatorFeatureNotice(
            feature: "widgets-live-activities",
            origin: .application,
            bundleID: "br.com.example.app",
            evidence: "NSSupportsLiveActivities",
            raisedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )

        let text = SimulatorProfileText.noticeText(notice)

        #expect(text.contains("br.com.example.app"))
        #expect(text.contains("NSSupportsLiveActivities"))
        #expect(text.contains("trail simulator services enable widgets-live-activities"))
    }

    @Test("A stock Simulator lists every feature as on")
    func stockListsEverythingOn() {
        let profile = TrailSimulatorProfile(
            slimEnabled: false,
            deviceID: "ios:one",
            settings: .init(
                slimEnabled: false,
                enabledFeatures: [],
                disabledFeatures: [],
                keepLabels: []
            ),
            state: nil,
            notices: []
        )

        let text = SimulatorProfileText.list(catalog: Self.catalog, profile: profile)

        #expect(!text.contains("[off]"))
        #expect(text.contains("Simulators: stock"))
    }

    @Test("Apple widgets on the home screen are offered, never cleared by themselves")
    func homeScreenIsAnOffer() {
        let text = SimulatorProfileText.homeLayoutText(
            TrailSimulatorHomeLayout(appleWidgets: 7, pending: nil, canRestore: false)
        )

        #expect(text?.contains("7 Apple widgets") == true)
        #expect(text?.contains("trail simulator services clear-widgets") == true)
    }

    @Test("A clear the person asked for says when it lands, and a cleared screen says how to undo")
    func homeScreenPendingAndRestore() {
        let pending = SimulatorProfileText.homeLayoutText(
            TrailSimulatorHomeLayout(appleWidgets: 7, pending: .clearAppleWidgets, canRestore: false)
        )
        let cleared = SimulatorProfileText.homeLayoutText(
            TrailSimulatorHomeLayout(appleWidgets: 0, pending: nil, canRestore: true)
        )
        let nothing = SimulatorProfileText.homeLayoutText(
            TrailSimulatorHomeLayout(appleWidgets: 0, pending: nil, canRestore: false)
        )

        #expect(pending?.contains("next boot") == true)
        #expect(cleared?.contains("trail simulator services restore-home") == true)
        #expect(nothing == nil)
    }

    @Test("A measurement reads in processes and megabytes, with the host's own pressure")
    func measurementReadsInPlainUnits() {
        let text = SimulatorProfileText.measurement(
            TrailSimulatorMeasurement(
                deviceID: "ios:one",
                booted: true,
                processCount: 112,
                physicalFootprintBytes: 3_221_225_472,
                heaviest: [
                    .init(pid: 42, name: "SpringBoard", physicalFootprintBytes: 199_229_440),
                ],
                hostLoadAverage1m: 42.68,
                hostSwapUsedBytes: 7_516_192_768
            )
        )

        #expect(text.contains("ios:one: 112 processes, 3072 MB."))
        #expect(text.contains("Host load 42.7, swap 7168 MB."))
        #expect(text.contains("SpringBoard: 190 MB"))
    }

    @Test("A Simulator that is not booted says so instead of reading as free")
    func measurementOfAnUnbootedDevice() {
        let text = SimulatorProfileText.measurement(
            TrailSimulatorMeasurement(
                deviceID: "ios:one",
                booted: false,
                processCount: nil,
                physicalFootprintBytes: nil,
                heaviest: [],
                hostLoadAverage1m: 3.5,
                hostSwapUsedBytes: 0
            )
        )

        #expect(text.contains("is not booted"))
        #expect(!text.contains("0 processes"))
    }

    // MARK: - Fixtures

    private static let catalog = TrailSimulatorProfileCatalog(
        version: 1,
        validatedRuntimeBuilds: ["24B114"],
        features: [
            .init(id: "photos-library", group: "media", requires: [], labels: ["com.apple.assetsd"]),
            .init(
                id: "widgets-live-activities",
                group: "home-screen",
                requires: ["wallpaper"],
                labels: ["com.apple.chronod"]
            ),
        ]
    )

    private static func profile(
        state: TrailSimulatorProfileState?,
        notices: [TrailSimulatorFeatureNotice] = []
    ) -> TrailSimulatorProfile {
        TrailSimulatorProfile(
            slimEnabled: true,
            deviceID: "ios:one",
            settings: .init(
                slimEnabled: true,
                enabledFeatures: ["photos-library"],
                disabledFeatures: [],
                keepLabels: []
            ),
            state: state,
            notices: notices
        )
    }

    private static func state(
        condition: TrailSimulatorProfileCondition,
        phase: TrailSimulatorProfilePhase?,
        effectiveDisabled: Int,
        lost: [String] = [],
        runningButDisabled: [String] = [],
        liveEnabled: [TrailSimulatorFeatureEnablement] = []
    ) -> TrailSimulatorProfileState {
        TrailSimulatorProfileState(
            condition: condition,
            phase: phase,
            desiredDisabled: [],
            effectiveDisabled: (0 ..< effectiveDisabled).map { "com.apple.job\($0)" },
            lost: lost,
            runningButDisabled: runningButDisabled,
            missingInRuntime: [],
            liveEnabledFeatures: liveEnabled,
            catalogVersion: 1,
            runtimeBuild: "24B114"
        )
    }
}
