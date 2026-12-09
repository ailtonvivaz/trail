import Observation
import TrailLogging

private let hostCameraLogger = TrailLogger(.desktop, "host-camera")

@MainActor
@Observable
final class HostCameraController {
    private(set) var presentationState: HostCameraPresentationState = .inactive
    private(set) var catalog: DesktopHostCameraCatalog?
    private(set) var selectedDeviceID: String?
    private let filter = DesktopHostCameraFilter()

    private let deviceID: String
    private let service: any DesktopHostCameraServicing
    /// Asks macOS for Trail's camera grant. The app is the responsible process for its daemon and
    /// the emulators the daemon starts, so one grant covers every device's webcam source.
    private let requestHostCameraAccess: @Sendable () async -> Void
    private(set) var isRequestingAccess = false
    private var lifecycleRevision: UInt64 = 0
    private var followTask: Task<Void, Never>?
    private var grantReadTask: Task<Void, Never>?

    init(
        deviceID: String,
        service: any DesktopHostCameraServicing,
        requestHostCameraAccess: @escaping @Sendable () async -> Void = DesktopHostCameraAccess.request
    ) {
        self.deviceID = deviceID
        self.service = service
        self.requestHostCameraAccess = requestHostCameraAccess
    }

    /// Shows macOS's camera prompt, then tells the daemon the grant may have changed. The grant has
    /// no notification: the person answering the prompt is the event, not a poll.
    func requestAccess() {
        guard presentationState == .notDetermined, !isRequestingAccess else { return }
        isRequestingAccess = true
        let request = requestHostCameraAccess
        Task { [weak self] in
            await request()
            guard let self else { return }
            isRequestingAccess = false
            grantMayHaveChanged()
        }
    }

    /// The person answered the prompt or came back from System Settings. The `hostCameras` topic
    /// is shared in the daemon and a new subscription joins it, so subscribing again would show
    /// the reading it already has (the grant is read on a 60 s safety interval). One host-catalog
    /// read asks the daemon to look at the grant now; the daemon sees it changed and pushes the
    /// new snapshot on the topic this controller already follows. Nothing is applied from the
    /// read itself: the topic stays the only source of what is shown.
    func grantMayHaveChanged() {
        guard followTask != nil else { return }
        grantReadTask?.cancel()
        let service = self.service
        let deviceID = self.deviceID
        let revision = lifecycleRevision
        grantReadTask = Task { [weak self] in
            do {
                _ = try await service.listHostCameras(deviceID: deviceID)
            } catch is CancellationError {
                hostCameraLogger.debug("Host camera grant read cancelled for device \(deviceID, privacy: .id)")
            } catch {
                hostCameraLogger.debug(
                    "Host camera grant read failed for device \(deviceID, privacy: .id) code=\(error: error)"
                )
            }
            guard let self, revision == self.lifecycleRevision else { return }
            grantReadTask = nil
        }
    }

    var visibleDevices: [DesktopHostCameraDevice] {
        guard let catalog else { return [] }
        return catalog.devices.filter(filter.includes)
    }

    /// The camera Webcam takes when none was picked: the Mac's default (the catalog's selection)
    /// when it is listed and usable, otherwise the first usable listed camera.
    var defaultDeviceID: String? {
        let usable = visibleDevices.filter(\.supported)
        if let selectedDeviceID, usable.contains(where: { $0.id == selectedDeviceID }) {
            return selectedDeviceID
        }
        return usable.first?.id
    }

    var selectedDevice: DesktopHostCameraDevice? {
        guard let selectedDeviceID else { return nil }
        return catalog?.devices.first { $0.id == selectedDeviceID }
    }

    var diagnostics: [DesktopHostCameraDiagnostic] {
        catalog?.allDiagnostics ?? []
    }

    func activate() {
        guard followTask == nil else { return }
        follow()
    }

    func cancel() {
        lifecycleRevision &+= 1
        followTask?.cancel()
        followTask = nil
        grantReadTask?.cancel()
        grantReadTask = nil
        reset()
    }

    func tearDown() async {
        lifecycleRevision &+= 1
        let task = followTask
        followTask = nil
        task?.cancel()
        grantReadTask?.cancel()
        grantReadTask = nil
        await task?.value
        reset()
    }

    @discardableResult
    func selectDevice(id: String?) -> Bool {
        guard let id else {
            selectedDeviceID = nil
            return true
        }
        guard let device = catalog?.devices.first(where: { $0.id == id }), device.supported else {
            return false
        }
        selectedDeviceID = device.id
        return true
    }

    private func reset() {
        catalog = nil
        selectedDeviceID = nil
        presentationState = .inactive
    }

    /// Follows the `hostCameras` topic until cancelled: the first reading opens the screen, later
    /// ones replace it. A new subscription keeps what is shown until its snapshot arrives.
    private func follow() {
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        followTask?.cancel()
        if catalog == nil { presentationState = .loading }
        let service = self.service
        let deviceID = self.deviceID
        followTask = Task { [weak self] in
            let observation = await service.observeHostCameras(deviceID: deviceID)
            do {
                for try await observed in observation {
                    guard let self, revision == self.lifecycleRevision else { return }
                    switch observed {
                    case let .value(.success(catalog)):
                        apply(catalog)
                    case let .value(.failure(error)):
                        hostCameraLogger.debug(
                            "Host camera reading unavailable for device \(deviceID, privacy: .id) code=\(error: error)"
                        )
                        apply(failure: error)
                    case let .stale(error):
                        hostCameraLogger.debug(
                            "Host camera follow is reconnecting for device \(deviceID, privacy: .id) code=\(error: error)"
                        )
                    case .current, .gap:
                        break
                    }
                }
            } catch is CancellationError {
                hostCameraLogger.debug(
                    "Host camera follow cancelled for device \(deviceID, privacy: .id)"
                )
            } catch {
                hostCameraLogger.debug(
                    "Host camera follow ended for device \(deviceID, privacy: .id) code=\(error: error)"
                )
                guard let self, revision == self.lifecycleRevision else { return }
                apply(failure: PresentationError.map(error))
            }
        }
    }

    private func apply(failure error: PresentationError) {
        if case let .failed(current) = presentationState, current.technicalCode == error.technicalCode { return }
        presentationState = .failed(error)
    }

    private func apply(_ catalog: DesktopHostCameraCatalog) {
        let state: HostCameraPresentationState = switch catalog.authorization {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        case .notApplicable: .notApplicable
        }
        // The daemon pushes only changes, but a new subscription repeats the snapshot: leave the
        // views alone when nothing differs.
        guard catalog != self.catalog || state != presentationState else { return }
        let previousSelection = selectedDeviceID
        self.catalog = catalog
        if let previousSelection,
           catalog.devices.contains(where: { $0.id == previousSelection && $0.supported })
        {
            selectedDeviceID = previousSelection
        } else {
            selectedDeviceID = catalog.devices.first { $0.selected == true && $0.supported }?.id
        }
        presentationState = state
    }
}
