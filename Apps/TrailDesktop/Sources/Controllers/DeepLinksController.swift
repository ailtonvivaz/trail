import Foundation
import Observation
import TrailLogging

private enum DeepLinksInputLimits {
    static let maximumURLByteCount = 4_096
    static let maximumNameByteCount = 4_096
}

@MainActor
@Observable
final class DeepLinksController {
    private(set) var presentationState: DeepLinksPresentationState = .inactive
    private(set) var libraryState: DeepLinksLibraryState = .idle
    private(set) var actionState: DeepLinksActionState = .idle
    private(set) var capability: DesktopDeepLinksCapability?
    private(set) var links: [DesktopSavedDeepLink] = []
    private(set) var selectedLinkID: String?
    var presentedError: PresentationError?

    private let service: any DesktopDeepLinksServicing
    private var target: DesktopDeepLinksTarget?
    private var lifecycleRevision: UInt64 = 0
    private var loadTask: Task<Void, Never>?
    /// The load task once it has the first reading: it follows the `deepLinks` topic until the
    /// target changes, so a link saved or deleted elsewhere (CLI, MCP, another Desktop) shows here.
    private var followTask: Task<Void, Never>?
    private var actionTask: Task<Void, Never>?
    private var hasLoadedLibrary = false
    /// The newest topic reading that arrived while this controller's own save or delete ran: it is
    /// applied once the action's receipt landed, so another client's change is not lost.
    private var deferredReading: DesktopDeepLinkCollection?

    var selectedLink: DesktopSavedDeepLink? {
        guard let selectedLinkID else { return nil }
        return links.first { $0.id == selectedLinkID }
    }

    var isBusy: Bool { loadTask != nil || actionTask != nil }

    var canOpenSelected: Bool {
        selectedLink != nil && actionTask == nil && isAvailable(capability?.openURL)
    }

    var canDeleteSelected: Bool {
        selectedLink != nil && actionTask == nil && isAvailable(capability?.delete)
    }

    init(service: any DesktopDeepLinksServicing) {
        self.service = service
    }

    func setTarget(deviceID: String?, applicationID: String?) {
        guard let deviceID, !deviceID.isEmpty else {
            guard target != nil || presentationState != .requiresDevice else { return }
            invalidateInFlightWork()
            target = nil
            resetLoadedState()
            presentationState = .requiresDevice
            return
        }
        guard let applicationID, !applicationID.isEmpty else {
            guard target != nil || presentationState != .requiresApplication else { return }
            invalidateInFlightWork()
            target = nil
            resetLoadedState()
            presentationState = .requiresApplication
            return
        }
        let nextTarget = DesktopDeepLinksTarget(deviceID: deviceID, applicationID: applicationID)
        guard nextTarget != target || presentationState == .inactive else { return }
        invalidateInFlightWork()
        target = nextTarget
        resetLoadedState()
        presentationState = .loading
        libraryState = .loading
        beginLoad(target: nextTarget, revision: lifecycleRevision)
    }

    func select(_ id: String?) {
        guard id == nil || links.contains(where: { $0.id == id }) else { return }
        selectedLinkID = id
    }

    func save(urlText: String, nameText: String) {
        guard let target, actionTask == nil else { return }
        guard isAvailable(capability?.save) else {
            presentCapabilityError(
                capability?.save,
                fallbackCode: "deep_links_save_unavailable"
            )
            return
        }
        let url: URL
        do {
            url = try Self.validatedURL(urlText)
        } catch {
            presentValidationError(error)
            return
        }
        let trimmedName = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmedName.isEmpty ? url.absoluteString : trimmedName
        guard name.utf8.count <= DeepLinksInputLimits.maximumNameByteCount else {
            presentValidationError(DesktopDeepLinksServiceError.invalidResponse(
                "deep_links_name_too_long"
            ))
            return
        }
        beginAction(.save, target: target, url: url, name: name)
    }

    func open(urlText: String) {
        guard let target, actionTask == nil else { return }
        guard isAvailable(capability?.openURL) else {
            presentCapabilityError(
                capability?.openURL,
                fallbackCode: "deep_links_open_unavailable"
            )
            return
        }
        do {
            let url = try Self.validatedURL(urlText)
            beginAction(.open(url: url), target: target, url: url, name: nil)
        } catch {
            presentValidationError(error)
        }
    }

    func openSelected() {
        guard let selectedLink else { return }
        open(urlText: selectedLink.url.absoluteString)
    }

    func deleteSelected() {
        guard let target, let selectedLink, actionTask == nil else { return }
        guard isAvailable(capability?.delete) else {
            presentCapabilityError(
                capability?.delete,
                fallbackCode: "deep_links_delete_unavailable"
            )
            return
        }
        beginAction(
            .delete(id: selectedLink.id),
            target: target,
            url: nil,
            name: nil
        )
    }

    func canSave(urlText: String, nameText: String) -> Bool {
        guard actionTask == nil,
              isAvailable(capability?.save),
              (try? Self.validatedURL(urlText)) != nil
        else { return false }
        let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.utf8.count <= DeepLinksInputLimits.maximumNameByteCount
    }

    func canOpen(urlText: String) -> Bool {
        actionTask == nil
            && isAvailable(capability?.openURL)
            && (try? Self.validatedURL(urlText)) != nil
    }

    func dismissError() {
        presentedError = nil
    }

    func deactivate() {
        invalidateInFlightWork()
        target = nil
        resetLoadedState()
        presentationState = .inactive
    }

    func stop() async {
        lifecycleRevision &+= 1
        let loadTask = self.loadTask
        let actionTask = self.actionTask
        self.loadTask = nil
        self.actionTask = nil
        loadTask?.cancel()
        actionTask?.cancel()
        await loadTask?.value
        await actionTask?.value
        target = nil
        resetLoadedState()
        presentationState = .inactive
    }

    private func beginLoad(
        target: DesktopDeepLinksTarget,
        revision: UInt64
    ) {
        let service = self.service
        loadTask = Task { [weak self] in
            do {
                var capabilityFailure: (any Error)?
                do {
                    let capability = try await service.deepLinksCapability(target: target)
                    try Task.checkCancellation()
                    guard let self, self.isCurrent(target: target, revision: revision) else { return }
                    guard self.admit(capability) else {
                        finishLoad(revision: revision)
                        return
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // The topic below keeps going: its next reading retries this read.
                    capabilityFailure = error
                    DesktopLog.tools.debug("Deep Links capability read failed code=\(error: error)")
                }
                guard let self else { return }
                if let capabilityFailure { showLoadFailure(capabilityFailure) }

                let observation = await service.observeDeepLinks(target: target)
                var readings = observation.makeAsyncIterator()
                var opened = false
                while let observed = try await readings.next() {
                    try Task.checkCancellation()
                    guard self.isCurrent(target: target, revision: revision) else { return }
                    switch observed {
                    case let .value(.success(collection)):
                        // A save or delete of this controller in flight lands its own result first.
                        guard actionTask == nil || !opened else {
                            deferredReading = collection
                            continue
                        }
                        if self.capability == nil {
                            do {
                                let capability = try await service.deepLinksCapability(target: target)
                                try Task.checkCancellation()
                                guard self.isCurrent(target: target, revision: revision) else { return }
                                guard self.admit(capability) else {
                                    finishLoad(revision: revision)
                                    return
                                }
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                DesktopLog.tools.debug("Deep Links capability read failed code=\(error: error)")
                                continue
                            }
                        }
                        deferredReading = nil
                        try applyReading(collection, target: target)
                    case let .value(.failure(error)):
                        DesktopLog.tools.debug("Deep Links reading unavailable code=\(error: error)")
                        if !opened { showLoadFailure(error) }
                        continue
                    case let .stale(error):
                        DesktopLog.tools.debug("Deep Links follow is reconnecting code=\(error: error)")
                        continue
                    case .current, .gap:
                        continue
                    }
                    if !opened {
                        opened = true
                        followTask = loadTask
                        finishLoad(revision: revision)
                    }
                }
                if !opened { finishLoad(revision: revision) }
            } catch is CancellationError {
                guard let self, self.isCurrent(target: target, revision: revision) else {
                    DesktopLog.tools.debug("Deep Links load cancelled after target change")
                    return
                }
                presentationState = .cancelled
                libraryState = .cancelled
                finishLoad(revision: revision)
            } catch {
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                let mapped = Self.presentationError(error)
                if Self.isStale(error) {
                    presentationState = .stale(mapped)
                    libraryState = .stale(mapped)
                } else {
                    presentationState = .failed(mapped)
                    libraryState = .failed(mapped)
                }
                presentedError = mapped
                finishLoad(revision: revision)
                DesktopLog.tools.error(
                    "Deep Links load failed code=\(error: error)"
                )
            }
        }
    }

    private func applyReading(_ collection: DesktopDeepLinkCollection, target: DesktopDeepLinksTarget) throws {
        let validated = try Self.validate(collection, expectedTarget: target)
        let keep = selectedLinkID
        links = validated.links
        hasLoadedLibrary = true
        if let keep, links.contains(where: { $0.id == keep }) {
            selectedLinkID = keep
        } else {
            selectedLinkID = links.first?.id
        }
        libraryState = links.isEmpty ? .empty : .ready
    }

    /// After an action's receipt: the reading that came in meanwhile is newer than the receipt.
    private func applyDeferredReading(target: DesktopDeepLinksTarget) {
        guard let reading = deferredReading else { return }
        deferredReading = nil
        do {
            try applyReading(reading, target: target)
        } catch {
            DesktopLog.tools.debug("Deep Links deferred reading rejected code=\(error: error)")
        }
    }

    /// Applies a capability read; false when nothing in it can be shown (the states say why).
    private func admit(_ capability: DesktopDeepLinksCapability) -> Bool {
        self.capability = capability
        guard capability.hasUsableOperation else {
            let error = Self.capabilityError(
                capability.openURL,
                fallbackCode: "deep_links_capability_unavailable"
            )
            presentationState = .unavailable(error)
            libraryState = .unavailable(error)
            return false
        }
        presentationState = .ready
        guard capability.list.status != .unavailable else {
            libraryState = .unavailable(Self.capabilityError(
                capability.list,
                fallbackCode: "deep_links_list_unavailable"
            ))
            return false
        }
        return true
    }

    private func showLoadFailure(_ error: any Error) {
        let mapped = Self.presentationError(error)
        if Self.isStale(error) {
            presentationState = .stale(mapped)
            libraryState = .stale(mapped)
        } else {
            presentationState = .failed(mapped)
            libraryState = .failed(mapped)
        }
        presentedError = mapped
    }

    private func beginAction(
        _ mutation: DeepLinksMutation,
        target: DesktopDeepLinksTarget,
        url: URL?,
        name: String?
    ) {
        let revision = lifecycleRevision
        let service = self.service
        actionState = .running(mutation)
        presentedError = nil
        actionTask = Task { [weak self] in
            do {
                let saved: DesktopSavedDeepLink?
                switch mutation {
                case .save:
                    guard let url, let name else {
                        throw DesktopDeepLinksServiceError.invalidResponse(
                            "deep_links_save_arguments_missing"
                        )
                    }
                    saved = try await service.saveDeepLink(
                        target: target,
                        url: url,
                        name: name
                    )
                case let .delete(id):
                    try await service.deleteDeepLink(target: target, id: id)
                    saved = nil
                case let .open(url):
                    try await service.openDeepLink(target: target, url: url)
                    saved = nil
                }

                try Task.checkCancellation()
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                try applyActionResult(mutation, saved: saved, target: target)
                actionState = .succeeded(mutation)
                applyDeferredReading(target: target)
                finishAction(revision: revision)
            } catch is CancellationError {
                guard let self, self.isCurrent(target: target, revision: revision) else {
                    DesktopLog.tools.debug("Deep Links action cancelled after target change")
                    return
                }
                actionState = .cancelled
                finishAction(revision: revision)
            } catch {
                guard let self, self.isCurrent(target: target, revision: revision) else { return }
                let mapped = Self.presentationError(error)
                if Self.isStale(error) {
                    actionState = .stale(mapped)
                    libraryState = .stale(mapped)
                } else {
                    actionState = .failed(mapped)
                }
                presentedError = mapped
                applyDeferredReading(target: target)
                finishAction(revision: revision)
                DesktopLog.tools.error(
                    "Deep Links action failed code=\(error: error)"
                )
            }
        }
    }

    private func applyActionResult(
        _ mutation: DeepLinksMutation,
        saved: DesktopSavedDeepLink?,
        target: DesktopDeepLinksTarget
    ) throws {
        switch mutation {
        case .save:
            guard let saved,
                  saved.applicationID == target.applicationID,
                  Self.isValid(saved)
            else {
                throw DesktopDeepLinksServiceError.invalidResponse(
                    "deep_links_saved_target_mismatch"
                )
            }
            if hasLoadedLibrary {
                links.removeAll { $0.id == saved.id }
                links.insert(saved, at: 0)
                selectedLinkID = saved.id
                libraryState = .ready
            }
        case let .delete(id):
            if hasLoadedLibrary {
                links.removeAll { $0.id == id }
                if selectedLinkID == id { selectedLinkID = links.first?.id }
                libraryState = links.isEmpty ? .empty : .ready
            }
        case .open:
            break
        }
    }

    private func invalidateInFlightWork() {
        lifecycleRevision &+= 1
        loadTask?.cancel()
        actionTask?.cancel()
        followTask?.cancel()
        loadTask = nil
        actionTask = nil
        followTask = nil
        deferredReading = nil
    }

    private func resetLoadedState() {
        capability = nil
        links = []
        selectedLinkID = nil
        hasLoadedLibrary = false
        libraryState = .idle
        actionState = .idle
        presentedError = nil
    }

    private func finishLoad(revision: UInt64) {
        guard revision == lifecycleRevision else { return }
        loadTask = nil
    }

    private func finishAction(revision: UInt64) {
        guard revision == lifecycleRevision else { return }
        actionTask = nil
    }

    private func isCurrent(target: DesktopDeepLinksTarget, revision: UInt64) -> Bool {
        self.target == target && lifecycleRevision == revision
    }

    private func isAvailable(_ operation: DesktopToolOperationAvailability?) -> Bool {
        guard let operation else { return false }
        return operation.status != .unavailable
    }

    private func presentCapabilityError(
        _ operation: DesktopToolOperationAvailability?,
        fallbackCode: String
    ) {
        let error = Self.capabilityError(operation, fallbackCode: fallbackCode)
        actionState = .failed(error)
        presentedError = error
    }

    private func presentValidationError(_ error: any Error) {
        let mapped = PresentationError(
            kind: .invalidRequest,
            localizationKey: "error.invalid_request",
            technicalCode: (error as? DesktopDeepLinksServiceError)?.technicalCode
                ?? "deep_links_url_invalid",
            retryable: false
        )
        actionState = .failed(mapped)
        presentedError = mapped
    }

    nonisolated private static func validatedURL(_ text: String) throws -> URL {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty,
              normalized.utf8.count <= DeepLinksInputLimits.maximumURLByteCount,
              let url = URL(string: normalized),
              url.baseURL == nil,
              url.scheme?.isEmpty == false
        else {
            throw DesktopDeepLinksServiceError.invalidResponse("deep_links_url_invalid")
        }
        return url
    }

    nonisolated private static func validate(
        _ collection: DesktopDeepLinkCollection,
        expectedTarget: DesktopDeepLinksTarget
    ) throws -> DesktopDeepLinkCollection {
        guard collection.applicationID == expectedTarget.applicationID else {
            throw DesktopDeepLinksServiceError.invalidResponse(
                "deep_links_collection_target_mismatch"
            )
        }
        var ids: Set<String> = []
        guard collection.links.allSatisfy({ link in
            link.applicationID == expectedTarget.applicationID
                && ids.insert(link.id).inserted
                && isValid(link)
        }) else {
            throw DesktopDeepLinksServiceError.invalidResponse(
                "deep_links_collection_invalid"
            )
        }
        return collection
    }

    nonisolated private static func isValid(_ link: DesktopSavedDeepLink) -> Bool {
        !link.id.isEmpty
            && !link.name.isEmpty
            && link.name.utf8.count <= DeepLinksInputLimits.maximumNameByteCount
            && link.url.baseURL == nil
            && link.url.scheme?.isEmpty == false
            && link.url.absoluteString.utf8.count <= DeepLinksInputLimits.maximumURLByteCount
            && link.createdAt.timeIntervalSinceReferenceDate.isFinite
    }

    nonisolated private static func capabilityError(
        _ operation: DesktopToolOperationAvailability?,
        fallbackCode: String
    ) -> PresentationError {
        PresentationError(
            kind: .capability,
            localizationKey: "error.capability_unavailable",
            technicalCode: operation?.diagnostic?.code ?? fallbackCode,
            retryable: false
        )
    }

    nonisolated private static func isStale(_ error: any Error) -> Bool {
        guard let serviceError = error as? DesktopDeepLinksServiceError else { return false }
        if case .staleTarget = serviceError { return true }
        return false
    }

    nonisolated private static func presentationError(_ error: any Error) -> PresentationError {
        if let serviceError = error as? DesktopDeepLinksServiceError {
            switch serviceError {
            case let .staleTarget(code):
                return PresentationError(
                    kind: .device,
                    localizationKey: "error.device_unavailable",
                    technicalCode: code,
                    retryable: true
                )
            case let .invalidResponse(code):
                return PresentationError(
                    kind: .unexpected,
                    localizationKey: "error.unexpected",
                    technicalCode: code,
                    retryable: false
                )
            }
        }
        return PresentationError.map(error)
    }
}
