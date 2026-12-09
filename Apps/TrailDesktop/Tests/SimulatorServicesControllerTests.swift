import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@MainActor
struct SimulatorServicesControllerTests {
    /// Follows like the Info does: the topic's first reading opens the screen.
    private func follow(
        _ controller: SimulatorServicesController,
        _ service: ServicesSpy,
        application: String?
    ) async throws -> Task<Void, Never> {
        let following = Task { await controller.follow(applicationID: application) }
        await service.waitForObservation()
        await service.send(.value(.success(await service.reading())))
        for _ in 0 ..< 100 where controller.profile == nil || (application != nil && controller.profile?.application == nil) {
            try await Task.sleep(for: .milliseconds(10))
        }
        return following
    }

    @Test("With an app, services sit in what it uses, may use and does not use, then the device")
    func sectionsFollowTheApp() async throws {
        let service = ServicesSpy()
        let controller = SimulatorServicesController(deviceID: "ios:one", service: service)

        let following = try await follow(controller, service, application: "com.example.app")

        #expect(controller.sections.map(\.use) == [.uses, .mayUse, .doesNotUse, .device])
        #expect(controller.sections.map { $0.features.map(\.id) } == [
            ["push"], ["photos-library"], ["calling-callkit"], ["wallpaper"],
        ])
        #expect(controller.declaredEvidence == ["push": "aps-environment"])
        following.cancel()
        await following.value
    }

    @Test("Without an app, the app's services share one section and the device keeps its own")
    func sectionsWithoutAnApp() async throws {
        let service = ServicesSpy()
        let controller = SimulatorServicesController(deviceID: "ios:one", service: service)

        let following = try await follow(controller, service, application: nil)

        #expect(controller.sections.map(\.use) == [nil, .device])
        following.cancel()
        await following.value
    }

    @Test("A slim device reads what is on from its settings; the power switch is everything off")
    func onOffFollowsTheSettings() async throws {
        let service = ServicesSpy(enabled: ["push"])
        let controller = SimulatorServicesController(deviceID: "ios:one", service: service)
        let following = try await follow(controller, service, application: nil)

        #expect(controller.offCount == 3)
        #expect(!controller.everythingOff)

        controller.setAll(on: false)
        await service.waitForChanges(1)
        try? await Task.sleep(for: .milliseconds(50))

        #expect(await service.changes == ["all:off"])
        #expect(controller.everythingOff)
        following.cancel()
        await following.value
    }

    @Test("A change keeps the app's declarations already read")
    func changeKeepsTheApplication() async throws {
        let service = ServicesSpy()
        let controller = SimulatorServicesController(deviceID: "ios:one", service: service)
        let following = try await follow(controller, service, application: "com.example.app")

        controller.removeAppleWidgets()
        await service.waitForChanges(1)
        try? await Task.sleep(for: .milliseconds(50))

        #expect(await service.changes == ["clear_apple_widgets"])
        #expect(controller.profile?.application?.bundleID == "com.example.app")
        following.cancel()
        await following.value
    }

    @Test("A change arriving on the topic shows without any read, keeps the app's declarations and survives a failed reading")
    func followingKeepsTheApplication() async throws {
        let service = ServicesSpy()
        let controller = SimulatorServicesController(deviceID: "ios:one", service: service)
        let following = try await follow(controller, service, application: "com.example.app")
        #expect(controller.offCount == 4)

        await service.send(.value(.failure(CancellationError())))
        await service.send(.value(.success(service.followed(enabled: ["push", "photos-library"]))))
        for _ in 0 ..< 100 where controller.offCount != 2 {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(controller.offCount == 2)
        #expect(controller.profile?.application?.bundleID == "com.example.app")
        following.cancel()
        await following.value
    }
}

private actor ServicesSpy: DesktopSimulatorServicesServicing {
    private(set) var changes: [String] = []
    private var enabled: [String]

    init(enabled: [String] = []) {
        self.enabled = enabled
    }

    func simulatorServicesCatalog() async throws -> TrailSimulatorProfileCatalog {
        TrailSimulatorProfileCatalog(
            version: 2,
            validatedRuntimeBuilds: ["24B114"],
            features: [
                .init(id: "push", group: "notifications", requires: [], labels: ["com.apple.apsd"], absenceProves: true),
                .init(id: "photos-library", group: "media", requires: [], labels: ["com.apple.assetsd"]),
                .init(id: "calling-callkit", group: "telephony", requires: [], labels: ["com.apple.callservicesd"], absenceProves: true),
                .init(id: "wallpaper", group: "home-screen", requires: [], labels: ["com.apple.PosterBoard"], isDeviceFeature: true),
                .init(id: "telemetry-diagnostics", group: "telemetry", requires: [], labels: ["com.apple.triald"], hidden: true),
            ]
        )
    }

    func simulatorServices(deviceID: String, applicationID: String?) async throws -> TrailSimulatorProfile {
        profile(deviceID: deviceID, application: applicationID.map {
            .init(bundleID: $0, features: [.init(feature: "push", evidence: "aps-environment")])
        })
    }

    func changeSimulatorServices(
        _ change: TrailSimulatorProfileChange,
        deviceID: String
    ) async throws -> TrailSimulatorProfile {
        switch change {
        case let .setAll(on, _):
            changes.append("all:\(on ? "on" : "off")")
            enabled = on ? ["push", "photos-library", "calling-callkit", "wallpaper"] : []
        case .clearAppleWidgets:
            changes.append("clear_apple_widgets")
        default:
            changes.append("other")
        }
        return profile(deviceID: deviceID, application: nil)
    }

    private var observation: AsyncThrowingStream<
        DesktopObserved<Result<TrailSimulatorProfile, any Error>>, any Error
    >.Continuation?

    func observeSimulatorServices(
        deviceID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<TrailSimulatorProfile, any Error>>, any Error> {
        let (stream, continuation) = AsyncThrowingStream<
            DesktopObserved<Result<TrailSimulatorProfile, any Error>>, any Error
        >.makeStream()
        observation = continuation
        return stream
    }

    func waitForObservation() async {
        for _ in 0 ..< 100 where observation == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func send(_ element: DesktopObserved<Result<TrailSimulatorProfile, any Error>>) {
        observation?.yield(element)
    }

    /// The device's state as a follow reads it: without an app.
    func followed(enabled: [String]) -> TrailSimulatorProfile {
        self.enabled = enabled
        return profile(deviceID: "ios:one", application: nil)
    }

    /// The device's state as the topic's first reading carries it.
    func reading() -> TrailSimulatorProfile {
        profile(deviceID: "ios:one", application: nil)
    }

    func waitForChanges(_ count: Int) async {
        for _ in 0 ..< 100 where changes.count < count {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func profile(deviceID: String, application: TrailSimulatorApplicationFeatures?) -> TrailSimulatorProfile {
        TrailSimulatorProfile(
            slimEnabled: true,
            deviceID: deviceID,
            settings: .init(slimEnabled: true, enabledFeatures: enabled, disabledFeatures: [], keepLabels: []),
            state: nil,
            notices: [],
            homeLayout: .init(appleWidgets: 9, pending: nil, canRestore: false, appleWidgetsFootprintBytes: 400 * 1_048_576),
            application: application
        )
    }
}
