import Foundation
import Testing
@testable import TrailDesktop

@Suite("Desktop Host Camera controller")
struct HostCameraControllerTests {
    @MainActor
    @Test("Authorized catalog selects provider stable identifier")
    func authorizedSelection() async {
        let service = HostCameraServiceSpy(current: .success(catalog(selectedID: "external-2")))
        let controller = HostCameraController(deviceID: "ios:one", service: service)

        controller.activate()

        #expect(await eventuallyHostCamera { controller.presentationState == .authorized })
        #expect(controller.selectedDeviceID == "external-2")
        #expect(controller.selectedDevice?.id == "external-2")
        await controller.tearDown()
    }

    @MainActor
    @Test("Authorization states remain typed, each arriving on the topic")
    func typedAuthorizationStates() async {
        let service = HostCameraServiceSpy(current: .success(DesktopHostCameraCatalog(authorization: .denied)))
        let controller = HostCameraController(deviceID: "ios:one", service: service)

        controller.activate()
        #expect(await eventuallyHostCamera { controller.presentationState == .denied })
        for (authorization, state) in [
            (DesktopHostCameraAuthorization.restricted, HostCameraPresentationState.restricted),
            (.notDetermined, .notDetermined),
            (.notApplicable, .notApplicable),
        ] {
            await service.publish(.success(DesktopHostCameraCatalog(authorization: authorization)))
            #expect(await eventuallyHostCamera { controller.presentationState == state })
        }
        await controller.tearDown()
    }

    @MainActor
    @Test("An undetermined grant asks macOS once, then follows the topic again with the answer")
    func undeterminedGrantRequestsAccess() async {
        let service = HostCameraServiceSpy(current: .success(DesktopHostCameraCatalog(authorization: .notDetermined)))
        let requests = HostCameraAccessRequests()
        let controller = HostCameraController(
            deviceID: "android:one",
            service: service,
            requestHostCameraAccess: {
                // The grant has no notification: the daemon sees it on the catalog read that follows.
                await service.setFresh(.success(catalog(selectedID: "external-2")))
                await requests.record()
            }
        )

        controller.activate()
        #expect(await eventuallyHostCamera { controller.presentationState == .notDetermined })
        controller.requestAccess()
        #expect(await eventuallyHostCamera { controller.presentationState == .authorized })
        #expect(await requests.count == 1)
        // The daemon is asked to look at the grant once; no second subscription joins the topic.
        #expect(await service.subscriptionCount == 1)
        #expect(await service.catalogReadCount == 1)
        #expect(controller.isRequestingAccess == false)
        await controller.tearDown()
    }

    @MainActor
    @Test("Coming back from System Settings asks the daemon to read the grant, in any state")
    func returningFromSettingsReadsTheGrant() async {
        let service = HostCameraServiceSpy(current: .success(DesktopHostCameraCatalog(authorization: .denied)))
        let controller = HostCameraController(deviceID: "ios:one", service: service)

        controller.activate()
        #expect(await eventuallyHostCamera { controller.presentationState == .denied })
        await service.setFresh(.success(catalog(selectedID: "external-2")))
        controller.grantMayHaveChanged()
        #expect(await eventuallyHostCamera { controller.presentationState == .authorized })
        #expect(await service.subscriptionCount == 1)

        // Revoked while the app ran: authorized is not exempt.
        await service.setFresh(.success(DesktopHostCameraCatalog(authorization: .denied)))
        controller.grantMayHaveChanged()
        #expect(await eventuallyHostCamera { controller.presentationState == .denied })
        #expect(await service.catalogReadCount == 2)
        await controller.tearDown()
    }

    @MainActor
    @Test("A grant read without a followed topic does nothing")
    func grantReadNeedsFollowedTopic() async {
        let service = HostCameraServiceSpy(current: .success(catalog(selectedID: "x")))
        let controller = HostCameraController(deviceID: "ios:one", service: service)

        controller.grantMayHaveChanged()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await service.catalogReadCount == 0)
    }

    @MainActor
    @Test("Virtual cameras stay out of the list")
    func virtualCamerasAreHidden() async {
        let service = HostCameraServiceSpy(current: .success(DesktopHostCameraCatalog(
            authorization: .authorized,
            devices: [
                DesktopHostCameraDevice(id: "built-in", name: "FaceTime", kind: .builtIn, supported: true),
                DesktopHostCameraDevice(id: "obs", name: "OBS", kind: .virtual, supported: true),
                DesktopHostCameraDevice(id: "webcam1", name: "webcam1", kind: .unknown, supported: true),
            ]
        )))
        let controller = HostCameraController(deviceID: "android:one", service: service)

        controller.activate()
        #expect(await eventuallyHostCamera { controller.presentationState == .authorized })
        #expect(controller.visibleDevices.map(\.id) == ["built-in", "webcam1"])
        await controller.tearDown()
    }

    @MainActor
    @Test("A camera plugged in arrives on the topic without any reload")
    func changeArrivesWithoutRefresh() async {
        let service = HostCameraServiceSpy(current: .success(catalog(selectedID: "first")))
        let controller = HostCameraController(deviceID: "ios:one", service: service)

        controller.activate()
        #expect(await eventuallyHostCamera { controller.selectedDeviceID == "first" })
        await service.publish(.success(DesktopHostCameraCatalog(
            authorization: .authorized,
            devices: [
                DesktopHostCameraDevice(id: "first", name: "first", kind: .external, supported: true, selected: true),
                DesktopHostCameraDevice(id: "second", name: "second", kind: .external, supported: true),
            ]
        )))

        #expect(await eventuallyHostCamera { controller.visibleDevices.map(\.id) == ["first", "second"] })
        #expect(controller.selectedDeviceID == "first")
        #expect(await service.subscriptionCount == 1)
        await controller.tearDown()
    }

    @MainActor
    @Test("An unavailable reading shows its error and the next reading replaces it")
    func unavailableReadingIsReplaced() async {
        let service = HostCameraServiceSpy(current: .failure(
            PresentationError(
                kind: .capability,
                localizationKey: "error.unexpected",
                technicalCode: "capability_unavailable",
                retryable: false
            )
        ))
        let controller = HostCameraController(deviceID: "ios:one", service: service)

        controller.activate()
        #expect(await eventuallyHostCamera {
            if case .failed = controller.presentationState { return true }
            return false
        })
        await service.publish(.success(catalog(selectedID: "back")))

        #expect(await eventuallyHostCamera { controller.presentationState == .authorized })
        #expect(controller.selectedDeviceID == "back")
        await controller.tearDown()
    }

    @MainActor
    @Test("Tearing down ends the subscription")
    func tearDownEndsSubscription() async {
        let service = HostCameraServiceSpy(current: .success(catalog(selectedID: "current")))
        let controller = HostCameraController(deviceID: "ios:one", service: service)

        controller.activate()
        #expect(await eventuallyHostCamera { controller.selectedDeviceID == "current" })
        await controller.tearDown()

        #expect(controller.presentationState == .inactive)
        #expect(await eventuallyHostCamera { await service.activeSubscriptionCount == 0 })
    }
}

private actor HostCameraServiceSpy: DesktopHostCameraServicing {
    typealias Reading = Result<DesktopHostCameraCatalog, PresentationError>

    private var current: Reading
    private var continuations: [UUID: AsyncThrowingStream<DesktopObserved<Reading>, any Error>.Continuation] = [:]
    private(set) var subscriptionCount = 0
    private(set) var catalogReadCount = 0
    private var freshReading: Reading?

    var activeSubscriptionCount: Int { continuations.count }

    init(current: Reading) {
        self.current = current
    }

    func setCurrent(_ reading: Reading) {
        current = reading
    }

    /// A change on the topic: every open subscription receives it.
    func publish(_ reading: Reading) {
        current = reading
        continuations.values.forEach { $0.yield(.value(reading)) }
    }

    /// What the daemon does with a host-catalog read: it looks at the grant, and when it differs
    /// from what the topic last said, pushes the new snapshot to the subscribers.
    func listHostCameras(deviceID _: String) async throws -> DesktopHostCameraCatalog {
        catalogReadCount += 1
        if case let .success(fresh)? = freshReading, case let .success(known) = current, fresh != known {
            publish(.success(fresh))
        }
        switch current {
        case let .success(catalog): return catalog
        case let .failure(error): throw error
        }
    }

    /// The grant as the daemon would read it now, once a catalog read happens.
    func setFresh(_ reading: Reading) {
        freshReading = reading
    }

    /// Serves the topic: the snapshot on subscribe, then each `publish`.
    func observeHostCameras(
        deviceID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<Reading>, any Error> {
        subscriptionCount += 1
        let id = UUID()
        let (stream, continuation) = AsyncThrowingStream<DesktopObserved<Reading>, any Error>.makeStream()
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.remove(id) }
        }
        continuation.yield(.value(current))
        return stream
    }

    private func remove(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }
}

private func catalog(selectedID: String) -> DesktopHostCameraCatalog {
    DesktopHostCameraCatalog(
        authorization: .authorized,
        devices: [
            DesktopHostCameraDevice(
                id: selectedID,
                name: selectedID,
                kind: .external,
                supported: true,
                selected: true
            ),
        ]
    )
}

@MainActor
private func eventuallyHostCamera(
    timeout: Duration = .seconds(2),
    condition: @escaping @MainActor () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        await Task.yield()
    }
    return await condition()
}

private actor HostCameraAccessRequests {
    private(set) var count = 0
    func record() { count += 1 }
}
