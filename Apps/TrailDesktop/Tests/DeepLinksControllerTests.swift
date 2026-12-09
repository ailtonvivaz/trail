import Foundation
import Testing
@testable import TrailDesktop

@Suite("Desktop Deep Links controller")
struct DeepLinksControllerTests {
    @MainActor
    @Test("Missing device and application stay local")
    func missingTargetDoesNotCallService() async {
        let service = DeepLinksServiceSpy()
        let controller = DeepLinksController(service: service)

        controller.setTarget(deviceID: nil, applicationID: nil)
        #expect(controller.presentationState == .requiresDevice)

        controller.setTarget(deviceID: "ios:one", applicationID: nil)
        #expect(controller.presentationState == .requiresApplication)
        #expect(await service.snapshot().capabilityTargets.isEmpty)

        await controller.stop()
    }

    @MainActor
    @Test("Open remains usable when the saved-link library is unavailable")
    func partialCapabilityKeepsIndependentActionAvailable() async {
        let capability = makeDeepLinksCapability(
            list: .unavailable,
            save: .unavailable,
            delete: .unavailable,
            openURL: .degraded
        )
        let service = DeepLinksServiceSpy(capabilities: ["app.one": capability])
        let controller = DeepLinksController(service: service)

        controller.setTarget(deviceID: "ios:one", applicationID: "app.one")
        #expect(await eventuallyDeepLinks {
            if case .unavailable = controller.libraryState { return true }
            return false
        })
        #expect(controller.presentationState == .ready)
        #expect(await service.snapshot().listTargets.isEmpty)
        #expect(controller.canOpen(urlText: "trail-example://screen/home"))
        #expect(!controller.canSave(urlText: "trail-example://screen/home", nameText: ""))

        controller.open(urlText: "trail-example://screen/home")
        #expect(await eventuallyDeepLinks { await service.snapshot().openRequests.count == 1 })
        #expect(controller.actionState == .succeeded(
            .open(url: URL(string: "trail-example://screen/home")!)
        ))

        let request = await service.snapshot().openRequests.first
        #expect(request?.target == DesktopDeepLinksTarget(
            deviceID: "ios:one",
            applicationID: "app.one"
        ))
        await controller.stop()
    }

    @MainActor
    @Test("A collection pushed on the topic shows with no refresh and keeps the selection")
    func topicChangeShowsWithoutRefresh() async {
        let first = deepLink(id: "dl_new", applicationID: "app.one", name: "New")
        let second = deepLink(id: "dl_old", applicationID: "app.one", name: "Old")
        let service = DeepLinksServiceSpy(collections: [
            "app.one": DesktopDeepLinkCollection(
                applicationID: "app.one",
                links: [first, second]
            ),
        ])
        let controller = DeepLinksController(service: service)

        controller.setTarget(deviceID: "ios:one", applicationID: "app.one")
        #expect(await eventuallyDeepLinks { controller.libraryState == .ready })
        #expect(controller.links.map(\.id) == ["dl_new", "dl_old"])
        #expect(controller.selectedLinkID == "dl_new")

        controller.select("dl_old")
        let added = deepLink(id: "dl_added", applicationID: "app.one", name: "Added")
        await service.publish(DesktopDeepLinkCollection(
            applicationID: "app.one",
            links: [added, first, second]
        ))
        #expect(await eventuallyDeepLinks { controller.links.count == 3 })
        #expect(controller.links.map(\.id) == ["dl_added", "dl_new", "dl_old"])
        #expect(controller.selectedLinkID == "dl_old")
        #expect(await service.snapshot().listTargets.count == 1)

        await controller.stop()
    }

    @MainActor
    @Test("Save defaults its name to the URL and delete uses the authoritative target")
    func saveAndDeleteUseAuthoritativeTarget() async {
        let saved = deepLink(
            id: "dl_saved",
            applicationID: "app.one",
            name: "trail-example://saved"
        )
        let service = DeepLinksServiceSpy(
            collections: [
                "app.one": DesktopDeepLinkCollection(applicationID: "app.one", links: []),
            ],
            saveResults: ["app.one": saved]
        )
        let controller = DeepLinksController(service: service)

        controller.setTarget(deviceID: "ios:one", applicationID: "app.one")
        #expect(await eventuallyDeepLinks { controller.libraryState == .empty })

        controller.save(urlText: "  trail-example://saved  ", nameText: "  ")
        #expect(await eventuallyDeepLinks { controller.selectedLinkID == "dl_saved" })
        let saveRequest = await service.snapshot().saveRequests.first
        #expect(saveRequest?.target == DesktopDeepLinksTarget(
            deviceID: "ios:one",
            applicationID: "app.one"
        ))
        #expect(saveRequest?.url.absoluteString == "trail-example://saved")
        #expect(saveRequest?.name == "trail-example://saved")
        #expect(controller.links.first == saved)

        controller.deleteSelected()
        #expect(await eventuallyDeepLinks { await service.snapshot().deleteRequests.count == 1 })
        let deleteRequest = await service.snapshot().deleteRequests.first
        #expect(deleteRequest?.target == saveRequest?.target)
        #expect(deleteRequest?.id == "dl_saved")
        #expect(controller.libraryState == .empty)
        #expect(controller.selectedLinkID == nil)

        await controller.stop()
    }

    @MainActor
    @Test("A topic reading that arrives during this controller's save is applied after its receipt")
    func readingDuringSaveIsNotLost() async {
        let saved = deepLink(id: "dl_saved", applicationID: "app.one", name: "Saved")
        let other = deepLink(id: "dl_other", applicationID: "app.one", name: "Other client")
        let gate = DeepLinksGate()
        let service = DeepLinksServiceSpy(
            collections: ["app.one": DesktopDeepLinkCollection(applicationID: "app.one", links: [])],
            saveResults: ["app.one": saved]
        )
        await service.blockSave(applicationID: "app.one", with: gate)
        let controller = DeepLinksController(service: service)

        controller.setTarget(deviceID: "ios:one", applicationID: "app.one")
        #expect(await eventuallyDeepLinks { controller.libraryState == .empty })

        controller.save(urlText: "trail-example://saved", nameText: "Saved")
        #expect(await eventuallyDeepLinks { await service.snapshot().saveRequests.count == 1 })
        await service.publish(DesktopDeepLinkCollection(applicationID: "app.one", links: [other, saved]))
        for _ in 0..<20 { await Task.yield() }
        #expect(controller.links.isEmpty)

        await gate.open()
        #expect(await eventuallyDeepLinks { controller.links.map(\.id) == ["dl_other", "dl_saved"] })

        await controller.stop()
    }

    @MainActor
    @Test("A late list response cannot overwrite a replacement target")
    func targetChangeRejectsLateList() async {
        let gate = DeepLinksGate()
        let service = DeepLinksServiceSpy(collections: [
            "app.one": DesktopDeepLinkCollection(
                applicationID: "app.one",
                links: [deepLink(id: "dl_one", applicationID: "app.one", name: "One")]
            ),
            "app.two": DesktopDeepLinkCollection(
                applicationID: "app.two",
                links: [deepLink(id: "dl_two", applicationID: "app.two", name: "Two")]
            ),
        ])
        await service.blockList(applicationID: "app.one", with: gate)
        let controller = DeepLinksController(service: service)

        controller.setTarget(deviceID: "ios:one", applicationID: "app.one")
        #expect(await eventuallyDeepLinks {
            await service.snapshot().listTargets.contains { $0.applicationID == "app.one" }
        })

        controller.setTarget(deviceID: "ios:two", applicationID: "app.two")
        #expect(await eventuallyDeepLinks { controller.links.first?.id == "dl_two" })
        await gate.open()
        await Task.yield()

        #expect(controller.links.map(\.applicationID) == ["app.two"])
        #expect(controller.selectedLinkID == "dl_two")
        await controller.stop()
    }

    @MainActor
    @Test("A late save response cannot mutate a replacement target")
    func targetChangeRejectsLateSave() async {
        let gate = DeepLinksGate()
        let late = deepLink(id: "dl_late", applicationID: "app.one", name: "Late")
        let service = DeepLinksServiceSpy(
            collections: [
                "app.one": DesktopDeepLinkCollection(applicationID: "app.one", links: []),
                "app.two": DesktopDeepLinkCollection(
                    applicationID: "app.two",
                    links: [deepLink(id: "dl_two", applicationID: "app.two", name: "Two")]
                ),
            ],
            saveResults: ["app.one": late]
        )
        await service.blockSave(applicationID: "app.one", with: gate)
        let controller = DeepLinksController(service: service)

        controller.setTarget(deviceID: "ios:one", applicationID: "app.one")
        #expect(await eventuallyDeepLinks { controller.libraryState == .empty })
        controller.save(urlText: late.url.absoluteString, nameText: late.name)
        #expect(await eventuallyDeepLinks { await service.snapshot().saveRequests.count == 1 })

        controller.setTarget(deviceID: "ios:two", applicationID: "app.two")
        #expect(await eventuallyDeepLinks { controller.links.first?.id == "dl_two" })
        await gate.open()
        await Task.yield()

        #expect(controller.links.map(\.id) == ["dl_two"])
        #expect(controller.actionState == .idle)
        await controller.stop()
    }

    @MainActor
    @Test("Current stale and cancellation failures have explicit presentation states")
    func staleAndCancellationAreTypedStates() async {
        let staleService = DeepLinksServiceSpy(
            capabilityErrors: ["app.stale": .staleTarget("stale_target")]
        )
        let staleController = DeepLinksController(service: staleService)
        staleController.setTarget(deviceID: "ios:one", applicationID: "app.stale")
        #expect(await eventuallyDeepLinks {
            if case .stale = staleController.presentationState { return true }
            return false
        })

        let cancelledService = DeepLinksServiceSpy(
            capabilityErrors: ["app.cancelled": .cancelled]
        )
        let cancelledController = DeepLinksController(service: cancelledService)
        cancelledController.setTarget(deviceID: "ios:one", applicationID: "app.cancelled")
        #expect(await eventuallyDeepLinks {
            cancelledController.presentationState == .cancelled
                && cancelledController.libraryState == .cancelled
        })

        await staleController.stop()
        await cancelledController.stop()
    }
}

private actor DeepLinksGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

private actor DeepLinksServiceSpy: DesktopDeepLinksServicing {
    struct SaveRequest: Sendable {
        let target: DesktopDeepLinksTarget
        let url: URL
        let name: String
    }

    struct DeleteRequest: Sendable {
        let target: DesktopDeepLinksTarget
        let id: String
    }

    struct OpenRequest: Sendable {
        let target: DesktopDeepLinksTarget
        let url: URL
    }

    struct Snapshot: Sendable {
        let capabilityTargets: [DesktopDeepLinksTarget]
        let listTargets: [DesktopDeepLinksTarget]
        let saveRequests: [SaveRequest]
        let deleteRequests: [DeleteRequest]
        let openRequests: [OpenRequest]
    }

    enum ConfiguredError: Error, Sendable {
        case staleTarget(String)
        case cancelled
    }

    private let capabilities: [String: DesktopDeepLinksCapability]
    private let collections: [String: DesktopDeepLinkCollection]
    private let saveResults: [String: DesktopSavedDeepLink]
    private let capabilityErrors: [String: ConfiguredError]
    private var listGates: [String: DeepLinksGate] = [:]
    private var saveGates: [String: DeepLinksGate] = [:]
    private var capabilityTargets: [DesktopDeepLinksTarget] = []
    private var listTargets: [DesktopDeepLinksTarget] = []
    private var saveRequests: [SaveRequest] = []
    private var deleteRequests: [DeleteRequest] = []
    private var openRequests: [OpenRequest] = []

    init(
        capabilities: [String: DesktopDeepLinksCapability] = [:],
        collections: [String: DesktopDeepLinkCollection] = [:],
        saveResults: [String: DesktopSavedDeepLink] = [:],
        capabilityErrors: [String: ConfiguredError] = [:]
    ) {
        self.capabilities = capabilities
        self.collections = collections
        self.saveResults = saveResults
        self.capabilityErrors = capabilityErrors
    }

    func blockList(applicationID: String, with gate: DeepLinksGate) {
        listGates[applicationID] = gate
    }

    func blockSave(applicationID: String, with gate: DeepLinksGate) {
        saveGates[applicationID] = gate
    }

    func deepLinksCapability(
        target: DesktopDeepLinksTarget
    ) async throws -> DesktopDeepLinksCapability {
        capabilityTargets.append(target)
        if let error = capabilityErrors[target.applicationID] {
            switch error {
            case let .staleTarget(code):
                throw DesktopDeepLinksServiceError.staleTarget(code)
            case .cancelled:
                throw CancellationError()
            }
        }
        return capabilities[target.applicationID] ?? makeDeepLinksCapability()
    }

    func listDeepLinks(
        target: DesktopDeepLinksTarget
    ) async throws -> DesktopDeepLinkCollection {
        listTargets.append(target)
        let gate = listGates[target.applicationID]
        let result = collections[target.applicationID]
            ?? DesktopDeepLinkCollection(applicationID: target.applicationID, links: [])
        if let gate { await gate.wait() }
        return result
    }

    func saveDeepLink(
        target: DesktopDeepLinksTarget,
        url: URL,
        name: String
    ) async throws -> DesktopSavedDeepLink {
        saveRequests.append(SaveRequest(target: target, url: url, name: name))
        let gate = saveGates[target.applicationID]
        let result = saveResults[target.applicationID]
        if let gate { await gate.wait() }
        guard let result else { throw DesktopDeepLinksServiceError.invalidResponse("missing_save") }
        return result
    }

    func deleteDeepLink(target: DesktopDeepLinksTarget, id: String) async throws {
        deleteRequests.append(DeleteRequest(target: target, id: id))
    }

    func openDeepLink(target: DesktopDeepLinksTarget, url: URL) async throws {
        openRequests.append(OpenRequest(target: target, url: url))
    }

    private var topicContinuations: [AsyncThrowingStream<
        DesktopObserved<Result<DesktopDeepLinkCollection, any Error>>, any Error
    >.Continuation] = []

    /// First reading is the configured collection; later ones are what the test publishes.
    func observeDeepLinks(
        target: DesktopDeepLinksTarget
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopDeepLinkCollection, any Error>>, any Error> {
        let first: Result<DesktopDeepLinkCollection, any Error>
        do {
            first = .success(try await listDeepLinks(target: target))
        } catch {
            first = .failure(error)
        }
        let (stream, continuation) = AsyncThrowingStream<
            DesktopObserved<Result<DesktopDeepLinkCollection, any Error>>, any Error
        >.makeStream()
        continuation.yield(.value(first))
        topicContinuations.append(continuation)
        return stream
    }

    func publish(_ collection: DesktopDeepLinkCollection) {
        for continuation in topicContinuations {
            continuation.yield(.value(.success(collection)))
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            capabilityTargets: capabilityTargets,
            listTargets: listTargets,
            saveRequests: saveRequests,
            deleteRequests: deleteRequests,
            openRequests: openRequests
        )
    }
}

private func makeDeepLinksCapability(
    list: DesktopToolOperationStatus = .ready,
    save: DesktopToolOperationStatus = .ready,
    delete: DesktopToolOperationStatus = .ready,
    openURL: DesktopToolOperationStatus = .ready
) -> DesktopDeepLinksCapability {
    DesktopDeepLinksCapability(
        list: .init(status: list, diagnostic: nil),
        save: .init(status: save, diagnostic: nil),
        delete: .init(status: delete, diagnostic: nil),
        openURL: .init(status: openURL, diagnostic: nil)
    )
}

private func deepLink(
    id: String,
    applicationID: String,
    name: String,
    url: URL = URL(string: "trail-example://screen/home")!,
    createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
) -> DesktopSavedDeepLink {
    DesktopSavedDeepLink(
        id: id,
        applicationID: applicationID,
        name: name,
        url: url,
        createdAt: createdAt
    )
}

@MainActor
private func eventuallyDeepLinks(
    attempts: Int = 20_000,
    _ predicate: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await predicate() { return true }
        await Task.yield()
    }
    return false
}
