import Foundation
import Observation
import TrailAppUI
import TrailClient
import TrailLogging

enum ApplicationLifecycleOperation: String, Hashable, Sendable {
    case select
    case install
    case uninstall
    case launch
    case relaunch
    case activate
    case terminate
    case reset
    case clearData
    case openURL
}

struct ActiveApplicationOperation: Identifiable, Hashable, Sendable {
    let generation: UInt64
    let operation: ApplicationLifecycleOperation
    let targetApplicationID: String?

    var id: UInt64 { generation }
}

enum ApplicationLifecycleFeedback: Hashable, Sendable {
    case succeeded(
        generation: UInt64,
        operation: ApplicationLifecycleOperation
    )
    case failed(
        generation: UInt64,
        operation: ApplicationLifecycleOperation,
        error: PresentationError
    )

    var generation: UInt64 {
        switch self {
        case let .succeeded(generation, _), let .failed(generation, _, _):
            generation
        }
    }
}

@MainActor
@Observable
final class ApplicationController {
    private(set) var availability: CapabilityAvailability = .unknown
    private(set) var inventory: DesktopApplicationInventory?
    /// A fresh inventory can represent a reinstall with the same app ID, version and build.
    private(set) var inventoryRevision: UInt64 = 0
    /// True only while the initial `applications` reading or an explicit retry is in flight with
    /// no list yet; stops as soon as a reading fails or the observation ends.
    private(set) var isLoadingInventory = false
    /// Why the `applications` topic's latest reading is unavailable; the next reading replaces it.
    private(set) var inventoryError: PresentationError?
    private(set) var operationState: OperationPresentationState = .idle
    private(set) var lastReceipt: DesktopApplicationReceipt?
    private(set) var activeOperation: ActiveApplicationOperation?
    private(set) var lifecycleFeedback: ApplicationLifecycleFeedback?
    /// The file the last successful install came from, for its confirmation ("Sample.ipa").
    private(set) var installedArtifactName: String?
    /// The app the last successful install put on the device, when the platform names it (iOS
    /// does; Android does not yet). Installing never selects or opens it; `openInstalledApplication`
    /// does, on request.
    private(set) var installedApplicationID: String?
    private(set) var contextState = DesktopApplicationContextState()
    private(set) var contextOperationState: OperationPresentationState = .idle
    private(set) var selectedApplicationID: String? {
        didSet {
            if selectedApplicationID != oldValue { onSelectedApplicationChange?(selectedApplicationID) }
        }
    }
    /// Told when the selected app changes, for what follows it outside the inspector (the crash
    /// pill over the device).
    @ObservationIgnored var onSelectedApplicationChange: ((String?) -> Void)?
    private(set) var selectedApplicationIcon: DesktopApplicationIcon?
    /// Icons of the apps the app menu and the Apps tab show, fetched once through the same cache.
    private(set) var icons: [String: DesktopApplicationIcon] = [:]
    /// Apps that declare no icon or whose read failed, so a list that scrolls back does not ask
    /// again; cleared on each inventory, which retries a failure (an install still settling).
    @ObservationIgnored private var iconsUnavailable: Set<String> = []
    /// Typed per app in its detail (Apps tab), kept while the window lives; used whenever that
    /// app opens or reopens, whoever asks.
    var launchArgumentsByApplication: [String: String] = [:]
    /// Unsaved edits follow the app until its window closes.
    var pushDrafts: [String: PushDraft] = [:]
    var openURLText = ""
    var presentedError: PresentationError?
    /// An operation the daemon refused until the person confirms it (physical iPhone).
    var pendingConfirmation: DeviceEffectConfirmationRequest?

    private let deviceID: String
    private let service: any DesktopServicing
    private var task: Task<Void, Never>?
    private var operationGeneration: UInt64 = 0
    private var contextFollowTask: Task<Void, Never>?
    /// Follows the daemon's `applications` observation: an app installed or removed by anyone
    /// (the CLI, the MCP, `adb`, `simctl`, Xcode) shows without a refresh.
    private var inventoryFollowTask: Task<Void, Never>?
    private var inventoryFollowGeneration: UInt64 = 0
    private var inventoryRetryTask: Task<Void, Never>?
    private var inventoryRetryGeneration: UInt64 = 0
    private var contextFollowGeneration: UInt64 = 0
    private let iconCache = ApplicationIconCache()
    private var iconTask: Task<Void, Never>?
    private var iconGeneration: UInt64 = 0
    private var iconApplicationID: String?

    var isBusy: Bool { task != nil }

    var selectedApplication: DesktopApplication? {
        guard let selectedApplicationID else { return nil }
        return inventory?.applications.first { $0.id == selectedApplicationID }
    }

    /// The app the running operation acts on ("Abrindo Example App…" even before it is the
    /// selected one), falling back to the selected app.
    var activeOperationApplicationName: String? {
        if let targetID = activeOperation?.targetApplicationID,
           let target = inventory?.applications.first(where: { $0.id == targetID }) {
            return target.name
        }
        return selectedApplication?.name
    }

    var pickerApplications: [DesktopApplication] {
        inventory?.pickerApplications ?? []
    }

    var selectedPresence: DesktopApplicationPresence {
        guard let selectedApplicationID,
              contextState.value?.selectedApplicationID == selectedApplicationID
        else {
            return .unknown
        }
        return contextState.presence
    }

    /// Another app is in front and the selected one's own state is unknown (a system app in
    /// front, such as Safari, is never offered in place of the selection): the pill tells the
    /// selection is not in front and offers to open it, never claiming it runs.
    var selectedIsBehindAnotherApplication: Bool {
        guard let selectedApplicationID,
              let hintApplicationID = contextState.hintApplicationID,
              hintApplicationID != selectedApplicationID
        else { return false }
        return hintedApplication == nil && selectedPresence == .unknown
    }

    /// The focused app, offered in place of the selection. Only the focused one is in front: an
    /// app beside it on a split screen is not, so it is never offered.
    var hintedApplication: DesktopApplication? {
        guard let hintApplicationID = contextState.hintApplicationID,
              hintApplicationID != selectedApplicationID
        else {
            return nil
        }
        return inventory?.applications.first {
            $0.id == hintApplicationID && !$0.isSystem
        }
    }

    /// False on a physical iPhone: it offers no channel to wipe an app's data (the daemon answers
    /// `physical_unsupported`), so the action is not shown.
    let canClearData: Bool
    /// True on a physical iPhone: the daemon changes only the app under test there
    /// (`outside_app_under_test`), so an uninstall the user asks for on another app selects it first.
    let changesOnlyAppUnderTest: Bool

    init(
        deviceID: String,
        service: any DesktopServicing,
        canClearData: Bool = true,
        changesOnlyAppUnderTest: Bool = false
    ) {
        self.deviceID = deviceID
        self.service = service
        self.canClearData = canClearData
        self.changesOnlyAppUnderTest = changesOnlyAppUnderTest
    }

    func stop() async {
        operationGeneration &+= 1
        let stopGeneration = operationGeneration
        contextFollowGeneration &+= 1
        let stopContextGeneration = contextFollowGeneration
        inventoryFollowGeneration &+= 1
        let stopInventoryFollowGeneration = inventoryFollowGeneration
        inventoryRetryGeneration &+= 1
        let stopInventoryRetryGeneration = inventoryRetryGeneration
        iconGeneration &+= 1
        let stopIconGeneration = iconGeneration
        let acceptedTask = task
        let acceptedContextFollowTask = contextFollowTask
        let acceptedInventoryFollowTask = inventoryFollowTask
        let acceptedInventoryRetryTask = inventoryRetryTask
        let acceptedIconTask = iconTask
        acceptedTask?.cancel()
        acceptedContextFollowTask?.cancel()
        acceptedInventoryFollowTask?.cancel()
        acceptedInventoryRetryTask?.cancel()
        acceptedIconTask?.cancel()
        await acceptedTask?.value
        await acceptedContextFollowTask?.value
        await acceptedInventoryFollowTask?.value
        await acceptedInventoryRetryTask?.value
        await acceptedIconTask?.value
        guard operationGeneration == stopGeneration,
              contextFollowGeneration == stopContextGeneration,
              inventoryFollowGeneration == stopInventoryFollowGeneration,
              inventoryRetryGeneration == stopInventoryRetryGeneration,
              iconGeneration == stopIconGeneration
        else {
            return
        }
        await iconCache.removeAll()
        guard operationGeneration == stopGeneration,
              contextFollowGeneration == stopContextGeneration,
              inventoryFollowGeneration == stopInventoryFollowGeneration,
              inventoryRetryGeneration == stopInventoryRetryGeneration,
              iconGeneration == stopIconGeneration
        else {
            return
        }
        task = nil
        contextFollowTask = nil
        inventoryFollowTask = nil
        inventoryRetryTask = nil
        iconTask = nil
        activeOperation = nil
        lifecycleFeedback = nil
        operationState = .idle
        contextOperationState = .idle
        isLoadingInventory = false
        inventoryError = nil
        availability = .unknown
        contextState.reset()
        selectedApplicationIcon = nil
        iconApplicationID = nil
        icons = [:]
        iconsUnavailable = []
    }

    /// Follows the `applications` and `applicationContext` topics (idempotent). Their first
    /// readings open the screen; every later one replaces what is shown, so nothing re-reads.
    func start() {
        startContextFollowIfNeeded()
        startInventoryFollowIfNeeded()
    }

    /// Reads the app list on demand after an observation failure (e.g. a timeout) so the user
    /// does not wait for the daemon's safety interval.
    func retryInventory() {
        guard inventoryRetryTask == nil else {
            DesktopLog.application.debug("Ignoring concurrent application inventory retry")
            return
        }
        inventoryRetryGeneration &+= 1
        let generation = inventoryRetryGeneration
        inventoryError = nil
        if case .unavailable = availability {
            availability = .unknown
        }
        if inventory == nil {
            isLoadingInventory = true
        }
        startInventoryFollowIfNeeded()

        let service = self.service
        let deviceID = self.deviceID
        inventoryRetryTask = Task { [weak self] in
            defer {
                if let self, self.inventoryRetryGeneration == generation {
                    self.inventoryRetryTask = nil
                }
            }
            do {
                let next = try await service.applications(deviceID: deviceID)
                try Task.checkCancellation()
                guard let self, self.inventoryRetryGeneration == generation else { return }
                self.applyInventory(next)
            } catch is CancellationError {
                DesktopLog.application.debug("Application inventory retry cancelled")
                guard let self, self.inventoryRetryGeneration == generation else { return }
                if self.inventoryFollowTask == nil {
                    self.isLoadingInventory = false
                }
            } catch {
                guard let self, self.inventoryRetryGeneration == generation else { return }
                self.applyInventoryFailure(error)
            }
        }
    }

    func select(_ applicationID: String) {
        guard task == nil else {
            DesktopLog.application.debug("Ignoring application selection while an operation is running")
            return
        }
        run(
            operation: .lifecycle(.select),
            targetApplicationID: applicationID
        ) { [service, deviceID] in
            .receipt(try await service.selectApplication(deviceID: deviceID, applicationID: applicationID))
        }
    }

    @discardableResult
    func install(
        candidates: [URL],
        platform: DesktopDevicePlatform
    ) -> Bool {
        guard task == nil else {
            DesktopLog.application.debug("Ignoring application installation while an operation is running")
            return false
        }

        let artifactURL: URL
        do {
            artifactURL = try ApplicationArtifactPolicy.resolve(candidates, for: platform)
        } catch let error as ApplicationArtifactPolicyError {
            presentArtifactPolicyError(error, operation: .install)
            return false
        } catch {
            let mapped = PresentationError.map(error)
            publishImmediateFailure(operation: .install, error: mapped)
            DesktopLog.application.error("Application artifact validation failed code=\(error: error)")
            return false
        }

        run(
            operation: .lifecycle(.install),
            targetApplicationID: artifactURL.lastPathComponent
        ) { [service, deviceID] in
            .receipt(try await service.installApplication(deviceID: deviceID, artifactURL: artifactURL))
        }
        return true
    }

    /// Makes the just-installed app the active one and opens it: select, then launch, as one
    /// operation so the pill shows a single "Opening…" state.
    func openInstalledApplication() {
        guard let applicationID = installedApplicationID else {
            DesktopLog.application.debug("Open installed application ignored: the install named no application")
            return
        }
        let arguments = launchArguments(for: applicationID)
        run(
            operation: .lifecycle(.launch),
            targetApplicationID: applicationID
        ) { [service, deviceID] in
            _ = try await service.selectApplication(deviceID: deviceID, applicationID: applicationID)
            return .receipt(try await service.launchApplication(
                deviceID: deviceID,
                applicationID: applicationID,
                relaunch: false,
                arguments: arguments
            ))
        }
    }

    /// Acts on `applicationID` (the Apps tab acts on any app); the pill's own calls leave it out.
    func uninstall(_ applicationID: String? = nil) {
        guard let selectedApplicationID = applicationID ?? selectedApplicationID else { return }
        let selectsFirst = changesOnlyAppUnderTest && selectedApplicationID != self.selectedApplicationID
        run(
            operation: .lifecycle(.uninstall),
            targetApplicationID: selectedApplicationID
        ) { [service, deviceID] in
            if selectsFirst {
                _ = try await service.selectApplication(deviceID: deviceID, applicationID: selectedApplicationID)
            }
            return .receipt(try await service.uninstallApplication(
                deviceID: deviceID,
                applicationID: selectedApplicationID
            ))
        }
    }

    func launch(relaunch: Bool, applicationID: String? = nil) {
        let selectedApplicationID = applicationID ?? selectedApplicationID
        // No app known here: the daemon opens its own selection, which has no typed arguments.
        let arguments = selectedApplicationID.map(launchArguments(for:)) ?? []
        run(
            operation: .lifecycle(relaunch ? .relaunch : .launch),
            targetApplicationID: selectedApplicationID
        ) { [service, deviceID, selectedApplicationID] in
            .receipt(try await service.launchApplication(
                deviceID: deviceID,
                applicationID: selectedApplicationID,
                relaunch: relaunch,
                arguments: arguments
            ))
        }
    }

    /// The Apps tab's "Open": the app becomes the selection (the pill, crashes and deep links
    /// follow it) and opens with its own launch arguments. A system app only opens: the pill
    /// cannot show it as the app under test.
    func selectAndOpen(_ applicationID: String) {
        guard applicationID != selectedApplicationID else {
            launch(relaunch: false)
            return
        }
        if inventory?.applications.first(where: { $0.id == applicationID })?.isSystem == true {
            launch(relaunch: false, applicationID: applicationID)
            return
        }
        let arguments = launchArguments(for: applicationID)
        run(
            operation: .lifecycle(.launch),
            targetApplicationID: applicationID
        ) { [service, deviceID] in
            _ = try await service.selectApplication(deviceID: deviceID, applicationID: applicationID)
            return .receipt(try await service.launchApplication(
                deviceID: deviceID,
                applicationID: applicationID,
                relaunch: false,
                arguments: arguments
            ))
        }
    }

    func activate() {
        run(
            operation: .lifecycle(.activate),
            targetApplicationID: selectedApplicationID
        ) { [service, deviceID, selectedApplicationID] in
            .receipt(try await service.activateApplication(
                deviceID: deviceID,
                applicationID: selectedApplicationID
            ))
        }
    }

    func bringSelectedApplicationForward() {
        switch selectedPresence {
        case .background:
            activate()
        // Unknown (another app in front, the selection's state unread): a launch that does not
        // relaunch brings a running app forward as it is, and starts one that is not running.
        case .notRunning, .unknown:
            launch(relaunch: false)
        case .foreground, .obscured:
            break
        }
    }

    func terminate(_ applicationID: String? = nil) {
        let selectedApplicationID = applicationID ?? selectedApplicationID
        run(
            operation: .lifecycle(.terminate),
            targetApplicationID: selectedApplicationID
        ) { [service, deviceID, selectedApplicationID] in
            .receipt(try await service.terminateApplication(
                deviceID: deviceID,
                applicationID: selectedApplicationID
            ))
        }
    }

    func reset(_ applicationID: String? = nil) {
        let selectedApplicationID = applicationID ?? selectedApplicationID
        run(
            operation: .lifecycle(.reset),
            targetApplicationID: selectedApplicationID
        ) { [service, deviceID, selectedApplicationID] in
            .receipt(try await service.resetApplication(
                deviceID: deviceID,
                applicationID: selectedApplicationID
            ))
        }
    }

    /// Quits the app and erases its data; it stays installed and closed.
    func clearData(_ applicationID: String) {
        run(
            operation: .lifecycle(.clearData),
            targetApplicationID: applicationID
        ) { [service, deviceID] in
            .receipt(try await service.clearApplicationData(deviceID: deviceID, applicationID: applicationID))
        }
    }

    func sendPush(_ payload: Data, to applicationID: String) async throws -> SimulatedPushReceipt {
        guard selectedApplication?.id == applicationID else { throw CancellationError() }
        return try await service.sendPush(deviceID: deviceID, applicationID: applicationID, payload: payload)
    }

    /// One app's details for the Apps tab; the data size only when asked for.
    func details(_ applicationID: String, includeDataSize: Bool) async throws -> DesktopApplicationDetails {
        try await service.applicationDetails(
            deviceID: deviceID,
            applicationID: applicationID,
            includeDataSize: includeDataSize
        )
    }

    /// Copies the installed app into `directory`; returns the files written.
    func export(_ applicationID: String, to directory: URL) async throws -> [URL] {
        try await service.exportApplication(deviceID: deviceID, applicationID: applicationID, directory: directory)
    }

    /// The app's crashes, newest first, for the Apps tab (nil when they cannot be read).
    func crashes(_ applicationID: String) async -> [CrashSummary]? {
        do {
            return try await service.crashes(deviceID: deviceID, applicationID: applicationID)
                .sorted { $0.occurredAt > $1.occurredAt }
        } catch {
            DesktopLog.application.debug(
                "Crashes unavailable app=\(applicationID, privacy: .hash) error=\(error: error)"
            )
            return nil
        }
    }

    func openURL() {
        guard task == nil else {
            DesktopLog.application.debug("Ignoring Open URL while an application operation is running")
            return
        }
        guard let url = URL(string: openURLText), url.scheme != nil else {
            let error = PresentationError(
                kind: .invalidRequest,
                localizationKey: "error.invalid_url",
                technicalCode: "invalid_url",
                retryable: false
            )
            publishImmediateFailure(operation: .openURL, error: error)
            return
        }
        run(operation: .lifecycle(.openURL)) { [service, deviceID] in
            .receipt(try await service.openURL(deviceID: deviceID, url: url))
        }
    }

    func dismissLifecycleFeedback() {
        lifecycleFeedback = nil
    }

    func launchArguments(for applicationID: String) -> [String] {
        Self.parseArguments(launchArgumentsByApplication[applicationID] ?? "")
    }

    nonisolated static func parseArguments(_ value: String) -> [String] {
        value.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private enum ControllerOperation: Sendable {
        case lifecycle(ApplicationLifecycleOperation)

        var lifecycleOperation: ApplicationLifecycleOperation? {
            if case let .lifecycle(operation) = self { return operation }
            return nil
        }

        var logValue: String {
            switch self {
            case let .lifecycle(operation): operation.rawValue
            }
        }
    }

    private enum Result: Sendable {
        case receipt(DesktopApplicationReceipt)
    }

    private func startInventoryFollowIfNeeded() {
        guard inventoryFollowTask == nil else { return }
        inventoryFollowGeneration &+= 1
        let generation = inventoryFollowGeneration
        if inventory == nil, inventoryError == nil {
            isLoadingInventory = true
        }
        let service = self.service
        let deviceID = self.deviceID
        inventoryFollowTask = Task { [weak self] in
            do {
                for try await observed in await service.observeApplications(deviceID: deviceID) {
                    try Task.checkCancellation()
                    guard self?.inventoryFollowGeneration == generation else {
                        throw CancellationError()
                    }
                    switch observed {
                    case let .value(.success(next)):
                        self?.applyInventory(next)
                    case let .value(.failure(error)):
                        if self?.inventoryRetryTask != nil {
                            DesktopLog.application.debug(
                                "Ignoring application inventory failure while retry is running code=\(error: error)"
                            )
                        } else {
                            self?.applyInventoryFailure(error)
                        }
                    case let .stale(error):
                        DesktopLog.application.debug(
                            "Application inventory observation stale code=\(error: error)"
                        )
                    case .current:
                        DesktopLog.application.debug("Application inventory observation current after reconnect")
                    case .gap:
                        DesktopLog.application.debug(
                            "Application inventory observation reported a gap; the next value replaces it"
                        )
                    }
                }
            } catch is CancellationError {
                DesktopLog.application.debug("Application inventory follow cancelled")
            } catch {
                DesktopLog.application.debug(
                    "Application inventory follow ended code=\(error: error)"
                )
                if self?.inventoryFollowGeneration == generation {
                    self?.applyInventoryFailure(error)
                }
            }
            guard let self, self.inventoryFollowGeneration == generation else { return }
            self.inventoryFollowTask = nil
            if self.inventoryRetryTask == nil {
                self.isLoadingInventory = false
            }
        }
    }

    /// The first reading opens the list; a later one replaces it only when the apps changed. The
    /// selection follows the application context, so it stays unless its app is gone.
    private func applyInventory(_ next: DesktopApplicationInventory) {
        inventoryRevision &+= 1
        isLoadingInventory = false
        availability = .available
        inventoryError = nil
        inventoryRetryGeneration &+= 1
        inventoryRetryTask?.cancel()
        inventoryRetryTask = nil
        guard let current = inventory else {
            iconsUnavailable = []
            // The context may have arrived first and is the fresher source of the selection.
            selectedApplicationID = contextState.value?.selectedApplicationID ?? next.selectedApplicationID
            inventory = DesktopApplicationInventory(
                applications: next.applications,
                selectedApplicationID: selectedApplicationID
            )
            refreshSelectedApplicationIcon()
            return
        }
        guard next.applications != current.applications else { return }
        if let selected = selectedApplicationID, !next.applications.contains(where: { $0.id == selected }) {
            selectedApplicationID = nil
        }
        inventory = DesktopApplicationInventory(
            applications: next.applications,
            selectedApplicationID: selectedApplicationID
        )
        iconsUnavailable = []
        refreshSelectedApplicationIcon()
    }

    /// An unavailable reading: what is shown stays, and the next reading replaces the failure.
    private func applyInventoryFailure(_ error: any Error) {
        let mapped = PresentationError.map(error)
        DesktopLog.application.debug("Application inventory unavailable code=\(error: error)")
        isLoadingInventory = false
        inventoryError = mapped
        if inventory == nil, mapped.kind == .capability {
            availability = .unavailable(mapped)
        }
    }

    private func startContextFollowIfNeeded() {
        guard contextFollowTask == nil else { return }
        contextFollowGeneration &+= 1
        let generation = contextFollowGeneration
        let service = self.service
        let deviceID = self.deviceID

        contextFollowTask = Task { [weak self] in
            var terminalError: PresentationError?
            // One subscription on the client's shared connection: it reconnects and resubscribes
            // by itself, so this loop never reopens it. Leaving the loop ends the subscription.
            let observations = await service.observeApplicationContext(deviceID: deviceID)
            do {
                for try await observed in observations {
                    try Task.checkCancellation()
                    guard self?.contextFollowGeneration == generation else {
                        throw CancellationError()
                    }
                    switch observed {
                    case let .value(context):
                        self?.applyContext(context)
                    case let .stale(error):
                        // The last context stands while the client reconnects; the next value is
                        // the current one.
                        DesktopLog.application.debug(
                            "Application context observation stale code=\(error: error)"
                        )
                    case .current:
                        DesktopLog.application.debug("Application context observation current after reconnect")
                    case .gap:
                        DesktopLog.application.debug(
                            "Application context observation reported a gap; the next value replaces it"
                        )
                    }
                }
            } catch is CancellationError {
                DesktopLog.application.debug("Application context follow cancelled")
            } catch {
                terminalError = PresentationError.map(error)
                let technicalCode = terminalError?.technicalCode ?? "unknown"
                DesktopLog.application.debug(
                    "Application context follow ended code=\(technicalCode, privacy: .private)"
                )
            }

            guard let self, self.contextFollowGeneration == generation else { return }
            self.contextFollowTask = nil
            if let terminalError {
                self.contextOperationState = .failed(terminalError)
            }
        }
    }

    private func refreshSelectedApplicationIcon() {
        iconGeneration &+= 1
        let generation = iconGeneration
        iconTask?.cancel()
        iconTask = nil

        guard let applicationID = selectedApplicationID else {
            iconApplicationID = nil
            selectedApplicationIcon = nil
            return
        }
        if iconApplicationID != applicationID {
            iconApplicationID = applicationID
            selectedApplicationIcon = nil
        }

        let cache = iconCache
        let deviceID = self.deviceID
        let service = self.service
        iconTask = Task { [weak self] in
            do {
                let icon = try await cache.icon(
                    deviceID: deviceID,
                    applicationID: applicationID
                ) { request in
                    try await service.applicationIcon(
                        deviceID: request.deviceID,
                        applicationID: request.applicationID,
                        revisionHint: request.revisionHint
                    )
                }
                try Task.checkCancellation()
                guard let self,
                      self.iconGeneration == generation,
                      self.selectedApplicationID == applicationID
                else {
                    return
                }
                self.selectedApplicationIcon = icon
            } catch is CancellationError {
                DesktopLog.application.debug("Application icon refresh cancelled")
            } catch {
                let technicalCode = (error as? DesktopApplicationIconServiceError)?.technicalCode
                    ?? PresentationError.map(error).technicalCode
                DesktopLog.application.debug(
                    "Application icon refresh failed code=\(technicalCode, privacy: .private)"
                )
            }

            guard let self, self.iconGeneration == generation else { return }
            self.iconTask = nil
        }
    }

    /// Fetches the icons the app menu lists; already cached ones return at once.
    func loadPickerIcons() async {
        for application in pickerApplications {
            guard !Task.isCancelled else { return }
            await loadIcon(application.id)
        }
    }

    /// One app's icon, for a row or a detail as it appears (system apps too); asked once per
    /// inventory.
    func loadIcon(_ applicationID: String) async {
        guard icons[applicationID] == nil, !iconsUnavailable.contains(applicationID) else { return }
        do {
            let icon = try await iconCache.icon(
                deviceID: deviceID,
                applicationID: applicationID
            ) { [service] request in
                try await service.applicationIcon(
                    deviceID: request.deviceID,
                    applicationID: request.applicationID,
                    revisionHint: request.revisionHint
                )
            }
            try Task.checkCancellation()
            if let icon {
                icons[applicationID] = icon
            } else {
                iconsUnavailable.insert(applicationID)
            }
        } catch is CancellationError {
            return
        } catch {
            // A row scrolled away cancels its read, and the client maps the cancel to its own
            // error: only a read that was not cancelled marks the icon unavailable.
            guard !Task.isCancelled else {
                DesktopLog.application.debug(
                    "App icon read cancelled app=\(applicationID, privacy: .hash) error=\(error: error)"
                )
                return
            }
            let mapped = PresentationError.map(error)
            if !mapped.retryable {
                iconsUnavailable.insert(applicationID)
            }
            DesktopLog.application.debug(
                "App icon unavailable app=\(applicationID, privacy: .hash) retryable=\(mapped.retryable, privacy: .public) error=\(error: error)"
            )
        }
    }

    private func presentArtifactPolicyError(
        _ error: ApplicationArtifactPolicyError,
        operation: ApplicationLifecycleOperation
    ) {
        let mapped = PresentationError(
            kind: .invalidRequest,
            localizationKey: error.localizationKey,
            technicalCode: error.technicalCode,
            retryable: false
        )
        publishImmediateFailure(operation: operation, error: mapped)
        DesktopLog.application.error("Application artifact rejected code=\(error.technicalCode, privacy: .private)")
    }

    private func publishImmediateFailure(
        operation: ApplicationLifecycleOperation,
        error: PresentationError
    ) {
        operationGeneration &+= 1
        let generation = operationGeneration
        activeOperation = nil
        presentedError = nil
        operationState = .failed(error)
        lifecycleFeedback = .failed(
            generation: generation,
            operation: operation,
            error: error
        )
    }

    private func run(
        operation: ControllerOperation,
        targetApplicationID: String? = nil,
        confirmed: Bool = false,
        _ work: @escaping @Sendable () async throws -> Result
    ) {
        guard task == nil else {
            DesktopLog.application.debug("Ignoring concurrent application operation operation=\(operation.logValue, privacy: .private)")
            return
        }
        operationGeneration &+= 1
        let generation = operationGeneration
        if let lifecycleOperation = operation.lifecycleOperation {
            presentedError = nil
            lifecycleFeedback = nil
            activeOperation = ActiveApplicationOperation(
                generation: generation,
                operation: lifecycleOperation,
                targetApplicationID: targetApplicationID
            )
        }
        operationState = .running
        task = Task { [weak self] in
            defer {
                if let self, self.operationGeneration == generation {
                    self.task = nil
                }
            }
            do {
                let result = try await DeviceEffectConfirmation.run(confirmed: confirmed) { try await work() }
                try Task.checkCancellation()
                guard let self, self.operationGeneration == generation else { return }
                availability = .available
                // The receipt shows at once; the topics deliver whatever else the mutation changed.
                switch result {
                case let .receipt(receipt):
                    lastReceipt = receipt
                    let prior = selectedApplicationID
                    selectedApplicationID = receipt.selectedApplicationID
                    if inventory != nil, prior != selectedApplicationID { refreshSelectedApplicationIcon() }
                }
                operationState = .succeeded
                if let lifecycleOperation = operation.lifecycleOperation {
                    activeOperation = nil
                    if lifecycleOperation == .install {
                        installedArtifactName = targetApplicationID
                        installedApplicationID = lastReceipt?.applicationID
                    }
                    lifecycleFeedback = .succeeded(
                        generation: generation,
                        operation: lifecycleOperation
                    )
                }
            } catch is CancellationError {
                DesktopLog.application.debug("Application operation cancelled operation=\(operation.logValue, privacy: .private)")
                guard let self, self.operationGeneration == generation else { return }
                self.operationState = .idle
                self.activeOperation = nil
                self.lifecycleFeedback = nil
            } catch {
                guard let self, self.operationGeneration == generation else { return }
                if let effect = DeviceEffectConfirmation.effect(in: error) {
                    // Nothing ran: no failure to show. The click already was the person's yes, so
                    // only an effect that erases data asks again; any other runs again confirmed.
                    operationState = .idle
                    activeOperation = nil
                    let retry: @MainActor () -> Void = { [weak self] in
                        self?.run(
                            operation: operation,
                            targetApplicationID: targetApplicationID,
                            confirmed: true,
                            work
                        )
                    }
                    if effect.isDestructive {
                        pendingConfirmation = DeviceEffectConfirmationRequest(effect: effect, retry: retry)
                    } else {
                        // `task` is cleared by this task's `defer` after this body returns; run again
                        // from a new turn of the main actor, once it is nil.
                        Task { @MainActor in retry() }
                    }
                    return
                }
                // A lifecycle that fails midway may have changed the device (select and open
                // selects before it opens): the topics show what changed, no re-read.
                let mapped = PresentationError.map(error)
                if mapped.kind == .capability {
                    availability = .unavailable(mapped)
                }
                operationState = .failed(mapped)
                activeOperation = nil
                if let lifecycleOperation = operation.lifecycleOperation {
                    lifecycleFeedback = .failed(
                        generation: generation,
                        operation: lifecycleOperation,
                        error: mapped
                    )
                }
                DesktopLog.application.error("Application operation failed operation=\(operation.logValue, privacy: .private) code=\(error: error)")
            }
        }
    }

    private func applyContext(_ context: DesktopApplicationContext) {
        let priorApplicationID = selectedApplicationID
        if contextState.apply(context) {
            selectedApplicationID = context.selectedApplicationID
        }
        contextOperationState = .succeeded
        if inventory != nil, priorApplicationID != selectedApplicationID {
            refreshSelectedApplicationIcon()
        }
    }
}
