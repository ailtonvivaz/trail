import Foundation
import TrailClient
import TrailInstallation

struct TrailCommandSessionHold: Sendable {
    let acquiredSession: SessionSnapshot
    let events: AsyncThrowingStream<SessionHoldEvent, any Error>
    private let releaseOperation: @Sendable () async throws -> Void

    init(
        acquiredSession: SessionSnapshot,
        events: AsyncThrowingStream<SessionHoldEvent, any Error>,
        release: @escaping @Sendable () async throws -> Void
    ) {
        self.acquiredSession = acquiredSession
        self.events = events
        self.releaseOperation = release
    }

    func release() async throws {
        try await releaseOperation()
    }
}

struct TrailCommandScreenStream: Sendable {
    typealias EventHandler = @Sendable (ScreenStreamEvent) throws -> Void

    let opened: ScreenStreamOpened
    private let consumeEventsOperation: @Sendable (EventHandler) async throws -> Void
    private let closeOperation: @Sendable () async throws -> Void

    init(
        opened: ScreenStreamOpened,
        consumeEvents: @escaping @Sendable (EventHandler) async throws -> Void,
        close: @escaping @Sendable () async throws -> Void
    ) {
        self.opened = opened
        self.consumeEventsOperation = consumeEvents
        self.closeOperation = close
    }

    func consumeEvents(_ handler: @escaping EventHandler) async throws {
        try await consumeEventsOperation(handler)
    }

    func close() async throws {
        try await closeOperation()
    }
}

struct TrailCommandApplicationEnvironment: Sendable {
    let list: @Sendable (String) async throws -> ApplicationList
    var context: @Sendable (String) async throws -> ApplicationContextSnapshot = { _ in
        try unavailableOperation()
    }
    let select: @Sendable (String, String) async throws -> ApplicationOperationReceipt
    let install: @Sendable (String, URL) async throws -> ApplicationOperationReceipt
    let uninstall: @Sendable (String, String) async throws -> ApplicationOperationReceipt
    let launch: @Sendable (String, String?, ApplicationLaunchOptions) async throws -> ApplicationOperationReceipt
    let activate: @Sendable (String, String?) async throws -> ApplicationOperationReceipt
    let terminate: @Sendable (String, String?) async throws -> ApplicationOperationReceipt
    let reset: @Sendable (String, String?) async throws -> ApplicationOperationReceipt
    let openURL: @Sendable (String, URL) async throws -> ApplicationOperationReceipt
    var icon: @Sendable (String, String) async throws -> ApplicationIconResult = { _, _ in
        try unavailableOperation()
    }
    var clearData: @Sendable (String, String?) async throws -> ApplicationOperationReceipt = { _, _ in
        try unavailableOperation()
    }
    var details: @Sendable (String, String?, Bool) async throws -> ApplicationDetails = { _, _, _ in
        try unavailableOperation()
    }
    var export: @Sendable (String, String?, URL) async throws -> ApplicationExport = { _, _, _ in
        try unavailableOperation()
    }
    var microphonePresets: @Sendable (String) async throws -> MicrophonePresetCollection = { _ in
        try unavailableOperation()
    }
    var saveMicrophonePreset: @Sendable (MicrophonePreset) async throws -> MicrophonePresetCollection = { _ in
        try unavailableOperation()
    }
    var deleteMicrophonePreset: @Sendable (String, String) async throws -> MicrophonePresetCollection = { _, _ in
        try unavailableOperation()
    }
    var savedDeepLinks: @Sendable (String) async throws -> SavedDeepLinkCollection = { _ in
        try unavailableOperation()
    }
    var saveDeepLink: @Sendable (String, String, URL) async throws -> SavedDeepLinkCollection = {
        _, _, _ in try unavailableOperation()
    }
    var deleteDeepLink: @Sendable (String, String) async throws -> SavedDeepLinkDeletion = { _, _ in
        try unavailableOperation()
    }

    static let unavailable = Self(
        list: { _ in try unavailableOperation() },
        select: { _, _ in try unavailableOperation() },
        install: { _, _ in try unavailableOperation() },
        uninstall: { _, _ in try unavailableOperation() },
        launch: { _, _, _ in try unavailableOperation() },
        activate: { _, _ in try unavailableOperation() },
        terminate: { _, _ in try unavailableOperation() },
        reset: { _, _ in try unavailableOperation() },
        openURL: { _, _ in try unavailableOperation() }
    )

    static func live(client: TrailClient) -> Self {
        Self(
            list: { try await client.listApplications(deviceID: $0) },
            context: { try await client.applicationContext(deviceID: $0) },
            select: { try await client.selectApplication(deviceID: $0, applicationID: $1) },
            install: { try await client.installApplication(deviceID: $0, bundleURL: $1) },
            uninstall: { try await client.uninstallApplication(deviceID: $0, applicationID: $1) },
            launch: { try await client.launchApplication(deviceID: $0, applicationID: $1, options: $2) },
            activate: { try await client.activateApplication(deviceID: $0, applicationID: $1) },
            terminate: { try await client.terminateApplication(deviceID: $0, applicationID: $1) },
            reset: { try await client.resetApplication(deviceID: $0, applicationID: $1) },
            openURL: { try await client.openURL(deviceID: $0, url: $1) },
            icon: { try await client.applicationIcon(deviceID: $0, applicationID: $1) },
            clearData: { try await client.clearApplicationData(deviceID: $0, applicationID: $1) },
            details: { try await client.applicationDetails(deviceID: $0, applicationID: $1, includeDataSize: $2) },
            export: { try await client.exportApplication(deviceID: $0, applicationID: $1, destination: $2) },
            microphonePresets: { try await client.microphonePresets(applicationID: $0) },
            saveMicrophonePreset: { try await client.saveMicrophonePreset($0) },
            deleteMicrophonePreset: { try await client.deleteMicrophonePreset(id: $1, applicationID: $0) },
            savedDeepLinks: { try await client.savedDeepLinks(applicationID: $0) },
            saveDeepLink: { try await client.saveDeepLink(applicationID: $0, name: $1, url: $2) },
            deleteDeepLink: { try await client.deleteSavedDeepLink(applicationID: $0, linkID: $1) }
        )
    }

    private static func unavailableOperation<T>() throws -> T {
        throw TrailClientError(
            code: .internal,
            message: "No Runtime Application operation was configured."
        )
    }
}

/// Location readback, the saved places, and the trip.
struct TrailCommandLocationEnvironment: Sendable {
    var current: @Sendable (String) async throws -> LocationReadbackResult = { _ in
        try unavailableOperation()
    }
    var places: @Sendable () async throws -> LocationPlacesSnapshot = {
        try unavailableOperation()
    }
    var savePlace: @Sendable (UUID?, String, String?, LocationCoordinates, String?, Bool?) async throws
        -> LocationPlacesSnapshot = { _, _, _, _, _, _ in try unavailableOperation() }
    var setPlacePinned: @Sendable (UUID, Bool) async throws -> LocationPlacesSnapshot = { _, _ in
        try unavailableOperation()
    }
    var search: @Sendable (String, String?, Int?) async throws -> LocationSearchResult = { _, _, _ in
        try unavailableOperation()
    }
    var deletePlace: @Sendable (UUID) async throws -> LocationPlacesSnapshot = { _ in
        try unavailableOperation()
    }
    var startTrip: @Sendable (String, LocationTripDestination, LocationTravelMode) async throws
        -> LocationTripStatus = { _, _, _ in try unavailableOperation() }
    var trip: @Sendable (String) async throws -> LocationTripStatus = { _ in
        try unavailableOperation()
    }
    var controlTrip: @Sendable (String, LocationTripControlAction, LocationTravelMode?) async throws
        -> LocationTripStatus = { _, _, _ in try unavailableOperation() }

    static let unavailable = Self()

    static func live(client: TrailClient) -> Self {
        Self(
            current: { try await client.currentLocation(deviceID: $0) },
            places: { try await client.locationPlaces() },
            savePlace: {
                try await client.saveLocationPlace(
                    id: $0,
                    name: $1,
                    detail: $2,
                    coordinates: $3,
                    placeID: $4,
                    pinned: $5
                )
            },
            setPlacePinned: { try await client.setLocationPlacePinned(id: $0, pinned: $1) },
            search: { try await client.searchLocationPlaces(query: $0, deviceID: $1, limit: $2) },
            deletePlace: { try await client.deleteLocationPlace(id: $0) },
            startTrip: {
                try await client.startLocationTrip(
                    deviceID: $0,
                    destination: $1,
                    mode: $2
                )
            },
            trip: { try await client.locationTrip(deviceID: $0) },
            controlTrip: {
                try await client.controlLocationTrip(
                    deviceID: $0,
                    action: $1,
                    mode: $2
                )
            }
        )
    }

    private static func unavailableOperation<T>() throws -> T {
        throw TrailClientError(code: .internal, message: "No Location operation was configured.")
    }
}

/// Network flow queries, retained bodies, HAR export, and the network conditioner.
struct TrailCommandNetworkEnvironment: Sendable {
    var flows:
        @Sendable (String?, String, NetworkFlowQueryOperation, String?, Int, NetworkFlowQueryFilter)
            async throws -> NetworkFlowQueryResult = { _, _, _, _, _, _ in try unavailableOperation() }
    var body: @Sendable (String, String, NetworkBodyDirection) async throws
        -> NetworkBodyReadResult = { _, _, _ in try unavailableOperation() }
    var har: @Sendable (String) async throws -> NetworkHARExportResult = { _ in
        try unavailableOperation()
    }
    var conditionState: @Sendable (String) async throws -> NetworkConditionState = { _ in
        try unavailableOperation()
    }
    var applyCondition: @Sendable (String, NetworkCondition) async throws
        -> NetworkConditionState = { _, _ in try unavailableOperation() }
    var clearCondition: @Sendable (String) async throws -> NetworkConditionState = { _ in
        try unavailableOperation()
    }
    var reconcileCondition: @Sendable (String) async throws -> NetworkConditionState = { _ in
        try unavailableOperation()
    }

    static let unavailable = Self()

    static func live(client: TrailClient) -> Self {
        Self(
            flows: {
                try await client.queryNetworkFlows(
                    deviceID: $0,
                    trafficID: $1,
                    operation: $2,
                    flowID: $3,
                    limit: $4,
                    filter: $5
                )
            },
            body: { try await client.readNetworkFlowBody(trafficID: $0, flowID: $1, direction: $2) },
            har: { try await client.exportNetworkHAR(trafficID: $0) },
            conditionState: { try await client.networkConditionState(trafficID: $0) },
            applyCondition: { try await client.applyNetworkCondition(trafficID: $0, condition: $1) },
            clearCondition: { try await client.clearNetworkCondition(trafficID: $0) },
            reconcileCondition: { try await client.reconcileNetworkCondition(trafficID: $0) }
        )
    }

    private static func unavailableOperation<T>() throws -> T {
        throw TrailClientError(code: .internal, message: "No Network operation was configured.")
    }
}

/// The daemon's multiplexed observation channel, one stream per topic. The client
/// behind it reconnects and resubscribes by itself.
struct TrailCommandObservationEnvironment: Sendable {
    var devices: @Sendable () -> AsyncThrowingStream<TrailObserved<DeviceList>, any Error> = {
        unavailableStream()
    }
    var sessions: @Sendable () -> AsyncThrowingStream<TrailObserved<[SessionSnapshot]>, any Error> = {
        unavailableStream()
    }
    var applicationContext: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<ApplicationContextSnapshot>, any Error> = { _ in
            unavailableStream()
        }
    var crashes: @Sendable () -> AsyncThrowingStream<TrailObserved<CrashChange>, any Error> = {
        unavailableStream()
    }
    /// One app's permissions on a device: (deviceID, applicationID).
    var permissions: @Sendable (String, String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppPermissionsResult>>, any Error> = { _, _ in
            unavailableStream()
        }
    /// One device's Camera state as the Camera controller pushes it.
    var camera: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<CameraRuntimeHealthResult>>, any Error> = { _ in
            unavailableStream()
        }
    var microphone: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<MicrophoneState>, any Error> = { _ in
            unavailableStream()
        }
    /// One device's Location trip as the trip player pushes it.
    var locationTrip: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<LocationTripStatus>, any Error> = { _ in
            unavailableStream()
        }
    /// The road of one device's trip, pushed once per trip.
    var locationTripPath: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<LocationTripPath>, any Error> = { _ in
            unavailableStream()
        }
    /// Who uses one device.
    var deviceDrivers: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<DeviceDrivers>, any Error> = { _ in
            unavailableStream()
        }
    /// One device's screen reader state: on or off and which reader.
    var screenReader: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderStateResult>>, any Error> = { _ in
            unavailableStream()
        }
    /// The element under one device's screen reader cursor.
    var screenReaderCursor: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderReadResult>>, any Error> = { _ in
            unavailableStream()
        }
    /// What one device's screen reader says, phrase by phrase.
    var screenReaderSpeech: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<ScreenReaderUtterance>, any Error> = { _ in
            unavailableStream()
        }
    /// The network condition of one device's current traffic.
    var networkCondition: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkConditionState>>, any Error> = { _ in
            unavailableStream()
        }
    /// The Mac cameras one device's Camera can use as a webcam source.
    var hostCameras: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<HostCameraCatalogResult>>, any Error> = { _ in
            unavailableStream()
        }
    /// One device's screen geometry.
    var screenGeometry: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenInfo>>, any Error> = { _ in
            unavailableStream()
        }
    /// One device's simulated location.
    var location: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<LocationReadbackResult>>, any Error> = { _ in
            unavailableStream()
        }
    var microphonePresets: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<MicrophonePresetCollection>, any Error> = { _ in
            unavailableStream()
        }
    /// The live level of one of the Mac's inputs (nil: the default one).
    var microphoneInputLevel: @Sendable (String?)
        -> AsyncThrowingStream<TrailObserved<MicrophoneInputLevel>, any Error> = { _ in
            unavailableStream()
        }
    var soundOutput: @Sendable (String) -> AsyncThrowingStream<TrailObserved<SoundOutputState>, any Error> = { _ in
        AsyncThrowingStream { $0.finish() }
    }
    /// Trail Microphone and the open simulators without sound.
    var microphoneDriver: @Sendable () -> AsyncThrowingStream<TrailObserved<MicrophoneDriverState>, any Error> = {
        unavailableStream()
    }
    /// One application's saved Deep Links.
    var deepLinks: @Sendable (String) -> AsyncThrowingStream<TrailObserved<SavedDeepLinkCollection>, any Error> = { _ in
        unavailableStream()
    }
    /// One app's App Data sources: (deviceID, applicationID).
    var appDataSources: @Sendable (String, String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataSourceList>>, any Error> = { _, _ in
            unavailableStream()
        }
    /// One source's content: (deviceID, applicationID, sourceID).
    var appDataContent: @Sendable (String, String, String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataContentResult>>, any Error> = { _, _, _ in
            unavailableStream()
        }
    /// The first page of one table: (deviceID, applicationID, sourceID, table).
    var appDataTable: @Sendable (String, String, String, String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataTableResult>>, any Error> = { _, _, _, _ in
            unavailableStream()
        }
    /// The saved places.
    var locationPlaces: @Sendable () -> AsyncThrowingStream<TrailObserved<LocationPlacesSnapshot>, any Error> = {
        unavailableStream()
    }
    /// One app's perception snapshot: (deviceID, applicationID, intervalMs).
    var perception: @Sendable (String, String, Int?)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerceptionSnapshot>>, any Error> = { _, _, _ in
            unavailableStream()
        }
    /// One device's accessibility tree: (deviceID, detail, applicationID, layers, intervalMs).
    var accessibilityTree: @Sendable (String, AccessibilityTreeDetail, String?, Set<AccessibilityTreeLayer>, Int?)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilityTreeResult>>, any Error> = {
            _, _, _, _, _ in
            unavailableStream()
        }
    /// What stands between the user and the app on one device (protected screen, lock, biometric prompt).
    var screenGate: @Sendable (String) -> AsyncThrowingStream<TrailObserved<ScreenGate>, any Error> = { _ in
        unavailableStream()
    }
    /// One device's fold.
    var fold: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceFoldResult>>, any Error> = { _ in
            unavailableStream()
        }
    /// One device's performance sample: (deviceID, applicationID, processID).
    var performance: @Sendable (String, String?, Int?)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerformanceSample>>, any Error> = { _, _, _ in
            unavailableStream()
        }
    /// One Simulator's system services: (deviceID, bundleID).
    var simulatorServices: @Sendable (String, String?)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<TrailSimulatorProfile>>, any Error> = { _, _ in
            unavailableStream()
        }
    /// One device's accessibility settings: (deviceID, mode).
    var accessibilitySettings: @Sendable (String, AccessibilitySettingsReadMode)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilitySettingsResult>>, any Error> = { _, _ in
            unavailableStream()
        }
    /// One app's React Native inspection status: (deviceID, applicationID).
    var reactNative: @Sendable (String, String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ReactNativeStatus>>, any Error> = { _, _ in
            unavailableStream()
        }
    /// One device's Network capture state.
    var networkTraffic: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkTrafficState>>, any Error> = { _ in
            unavailableStream()
        }
    /// One device's biometric enrollment.
    var biometricEnrollment: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<BiometricEnrollmentResult>>, any Error> = { _ in
            unavailableStream()
        }
    /// The Capture gallery, newest first.
    var captures: @Sendable () -> AsyncThrowingStream<TrailObserved<CaptureListResult>, any Error> = {
        unavailableStream()
    }
    /// The shell art the daemon downloaded (global).
    var deviceArt: @Sendable () -> AsyncThrowingStream<TrailObserved<DeviceArtState>, any Error> = {
        unavailableStream()
    }
    /// What quitting does (global).
    var quitSettings: @Sendable () -> AsyncThrowingStream<TrailObserved<TrailQuitSettings>, any Error> = {
        unavailableStream()
    }
    /// What each platform needs before it has a device, and every setup job (global).
    var platformSetup: @Sendable () -> AsyncThrowingStream<TrailObserved<TrailPlatformSetupSnapshot>, any Error> = {
        unavailableStream()
    }
    /// The Doctor's host readiness, pushed on every change (global).
    var hostReadiness: @Sendable () -> AsyncThrowingStream<TrailObserved<HostReadinessReport>, any Error> = {
        unavailableStream()
    }
    /// The enabled MCP toolsets (global).
    var toolsets: @Sendable () -> AsyncThrowingStream<TrailObserved<TrailToolsetSettings>, any Error> = {
        unavailableStream()
    }
    /// Network sharing for physical devices (global).
    var networkSharing: @Sendable () -> AsyncThrowingStream<TrailObserved<TrailNetworkSharingStatus>, any Error> = {
        unavailableStream()
    }
    /// The `trail` command link in the user's terminal folder (global).
    var commandLink: @Sendable () -> AsyncThrowingStream<TrailObserved<CommandLinkState>, any Error> = {
        unavailableStream()
    }
    /// One device's installed applications.
    var applications: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ApplicationList>>, any Error> = { _ in
            unavailableStream()
        }
    /// One device's language, region, time zone and time.
    var regional: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<RegionalSettingsResult>>, any Error> = { _ in
            unavailableStream()
        }
    /// One physical Android device's own auto-rotate setting.
    var rotationLock: @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceRotationLockResult>>, any Error> = { _ in
            unavailableStream()
        }
    /// The Wi-Fi pairing attempts of physical devices (global, never a secret).
    var devicePairings: @Sendable ()
        -> AsyncThrowingStream<TrailObserved<PhysicalDevicePairingList>, any Error> = {
            unavailableStream()
        }

    static let unavailable = Self()

    static func live(client: TrailClient) -> Self {
        Self(
            devices: { client.observe(TrailObservationTopic<DeviceList>.devices) },
            sessions: { client.observe(TrailObservationTopic<[SessionSnapshot]>.sessions) },
            applicationContext: {
                client.observe(TrailObservationTopic<ApplicationContextSnapshot>.applicationContext(deviceID: $0))
            },
            crashes: { client.observe(TrailObservationTopic<CrashChange>.crashes) },
            permissions: { deviceID, applicationID in
                client.observe(TrailObservationTopic<TrailObservedReading<AppPermissionsResult>>.permissions(
                    deviceID: deviceID,
                    applicationID: applicationID
                ))
            },
            camera: {
                client.observe(TrailObservationTopic<TrailObservedReading<CameraRuntimeHealthResult>>.camera(
                    deviceID: $0
                ))
            },
            microphone: {
                client.observe(TrailObservationTopic<MicrophoneState>.microphone(deviceID: $0))
            },
            locationTrip: {
                client.observe(TrailObservationTopic<LocationTripStatus>.locationTrip(deviceID: $0))
            },
            locationTripPath: {
                client.observe(TrailObservationTopic<LocationTripPath>.locationTripPath(deviceID: $0))
            },
            deviceDrivers: {
                client.observe(TrailObservationTopic<DeviceDrivers>.deviceDrivers(deviceID: $0))
            },
            screenReader: {
                client.observe(TrailObservationTopic<TrailObservedReading<ScreenReaderStateResult>>.screenReader(
                    deviceID: $0
                ))
            },
            screenReaderCursor: {
                client.observe(
                    TrailObservationTopic<TrailObservedReading<ScreenReaderReadResult>>.screenReaderCursor(deviceID: $0)
                )
            },
            screenReaderSpeech: {
                client.observe(TrailObservationTopic<ScreenReaderUtterance>.screenReaderSpeech(deviceID: $0))
            },
            networkCondition: {
                client.observe(TrailObservationTopic<TrailObservedReading<NetworkConditionState>>.networkCondition(
                    deviceID: $0
                ))
            },
            hostCameras: {
                client.observe(TrailObservationTopic<TrailObservedReading<HostCameraCatalogResult>>.hostCameras(
                    deviceID: $0
                ))
            },
            screenGeometry: {
                client.observe(TrailObservationTopic<TrailObservedReading<ScreenInfo>>.screenGeometry(deviceID: $0))
            },
            location: {
                client.observe(TrailObservationTopic<TrailObservedReading<LocationReadbackResult>>.location(deviceID: $0))
            },
            microphonePresets: {
                client.observe(TrailObservationTopic<MicrophonePresetCollection>.microphonePresets(applicationID: $0))
            },
            microphoneInputLevel: {
                client.observe(TrailObservationTopic<MicrophoneInputLevel>.microphoneInputLevel(input: $0))
            },
            soundOutput: { client.observe(TrailObservationTopic<SoundOutputState>.soundOutput(deviceID: $0)) },
            microphoneDriver: { client.observe(TrailObservationTopic<MicrophoneDriverState>.microphoneDriver) },
            deepLinks: { client.observe(TrailObservationTopic<SavedDeepLinkCollection>.deepLinks(applicationID: $0)) },
            appDataSources: { deviceID, applicationID in
                client.observe(TrailObservationTopic<TrailObservedReading<AppDataSourceList>>.appDataSources(
                    deviceID: deviceID,
                    applicationID: applicationID
                ))
            },
            appDataContent: { deviceID, applicationID, sourceID in
                client.observe(TrailObservationTopic<TrailObservedReading<AppDataContentResult>>.appDataContent(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    sourceID: sourceID
                ))
            },
            appDataTable: { deviceID, applicationID, sourceID, table in
                client.observe(TrailObservationTopic<TrailObservedReading<AppDataTableResult>>.appDataTable(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    sourceID: sourceID,
                    table: table
                ))
            },
            locationPlaces: { client.observe(TrailObservationTopic<LocationPlacesSnapshot>.locationPlaces) },
            perception: { deviceID, applicationID, interval in
                client.observe(TrailObservationTopic<TrailObservedReading<PerceptionSnapshot>>.perception(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    intervalMilliseconds: interval
                ))
            },
            accessibilityTree: { deviceID, detail, applicationID, include, interval in
                client.observe(TrailObservationTopic<TrailObservedReading<AccessibilityTreeResult>>.accessibilityTree(
                    deviceID: deviceID,
                    detail: detail,
                    applicationID: applicationID,
                    include: include,
                    intervalMilliseconds: interval
                ))
            },
            screenGate: { client.observe(TrailObservationTopic<ScreenGate>.screenGate(deviceID: $0)) },
            fold: {
                client.observe(TrailObservationTopic<TrailObservedReading<DeviceFoldResult>>.deviceFold(deviceID: $0))
            },
            performance: { deviceID, applicationID, processID in
                client.observe(TrailObservationTopic<TrailObservedReading<PerformanceSample>>.performance(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    processID: processID
                ))
            },
            simulatorServices: { deviceID, bundleID in
                client.observe(TrailObservationTopic<TrailObservedReading<TrailSimulatorProfile>>.simulatorServices(
                    deviceID: deviceID,
                    bundleID: bundleID
                ))
            },
            accessibilitySettings: { deviceID, mode in
                client.observe(
                    TrailObservationTopic<TrailObservedReading<AccessibilitySettingsResult>>.accessibilitySettings(
                        deviceID: deviceID,
                        mode: mode
                    )
                )
            },
            reactNative: { deviceID, applicationID in
                client.observe(TrailObservationTopic<TrailObservedReading<ReactNativeStatus>>.reactNative(
                    deviceID: deviceID,
                    applicationID: applicationID
                ))
            },
            networkTraffic: {
                client.observe(TrailObservationTopic<TrailObservedReading<NetworkTrafficState>>.networkTraffic(
                    deviceID: $0
                ))
            },
            biometricEnrollment: {
                client.observe(
                    TrailObservationTopic<TrailObservedReading<BiometricEnrollmentResult>>.biometricEnrollment(deviceID: $0)
                )
            },
            captures: { client.observe(TrailObservationTopic<CaptureListResult>.captures) },
            deviceArt: { client.observe(TrailObservationTopic<DeviceArtState>.deviceArt) },
            quitSettings: { client.observe(TrailObservationTopic<TrailQuitSettings>.quitSettings) },
            platformSetup: { client.observe(TrailObservationTopic<TrailPlatformSetupSnapshot>.platformSetup) },
            hostReadiness: { client.observe(TrailObservationTopic<HostReadinessReport>.hostReadiness) },
            toolsets: { client.observe(TrailObservationTopic<TrailToolsetSettings>.toolsets) },
            networkSharing: { client.observe(TrailObservationTopic<TrailNetworkSharingStatus>.networkSharing) },
            commandLink: { client.observe(TrailObservationTopic<CommandLinkState>.commandLink) },
            applications: {
                client.observe(TrailObservationTopic<TrailObservedReading<ApplicationList>>.applications(deviceID: $0))
            },
            regional: {
                client.observe(TrailObservationTopic<TrailObservedReading<RegionalSettingsResult>>.regional(deviceID: $0))
            },
            rotationLock: {
                client.observe(
                    TrailObservationTopic<TrailObservedReading<DeviceRotationLockResult>>.deviceRotationLock(deviceID: $0)
                )
            },
            devicePairings: { client.observe(TrailObservationTopic<PhysicalDevicePairingList>.devicePairings) }
        )
    }

    private static func unavailableStream<Value: Sendable>()
        -> AsyncThrowingStream<TrailObserved<Value>, any Error>
    {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: TrailClientError(
                code: .internal,
                message: "No observation operation was configured."
            ))
        }
    }
}

struct TrailCommandLogFollow: Sendable {
    let opened: LogFollowOpened
    let events: AsyncThrowingStream<LogFollowEvent, any Error>
    private let closeOperation: @Sendable () async throws -> Void

    init(
        opened: LogFollowOpened,
        events: AsyncThrowingStream<LogFollowEvent, any Error>,
        close: @escaping @Sendable () async throws -> Void
    ) {
        self.opened = opened
        self.events = events
        self.closeOperation = close
    }

    func close() async throws {
        try await closeOperation()
    }
}

struct TrailCommandNetworkEventStream: Sendable {
    typealias EventHandler = @Sendable (NetworkEventStreamEvent) throws -> Void

    let opened: NetworkEventStreamOpened
    private let consumeEventsOperation: @Sendable (EventHandler) async throws -> Void
    private let closeOperation: @Sendable () async throws -> Void

    init(
        opened: NetworkEventStreamOpened,
        consumeEvents: @escaping @Sendable (EventHandler) async throws -> Void,
        close: @escaping @Sendable () async throws -> Void
    ) {
        self.opened = opened
        self.consumeEventsOperation = consumeEvents
        self.closeOperation = close
    }

    func consumeEvents(_ handler: @escaping EventHandler) async throws {
        try await consumeEventsOperation(handler)
    }

    func close() async throws {
        try await closeOperation()
    }
}

struct TrailCommandEnvironment: Sendable {
    let variables: [String: String]
    let clientInstanceID: String?
    let daemonStatus: @Sendable () async -> DaemonStatus
    let hostReadiness: @Sendable () async throws -> HostReadinessReport
    let daemonHealth: @Sendable () async throws -> DaemonHealth?
    let ensureDaemon: @Sendable () async throws -> RunningDaemon
    let shutdownDaemon: @Sendable () async throws -> DaemonShutdownResult?
    /// `daemon stop --shutdown-devices`: the started simulators and emulators first, then the daemon.
    let shutdownDaemonAndDevices: @Sendable () async throws -> DaemonShutdownResult?
    let devices: @Sendable () async throws -> DeviceList
    let startDevice: @Sendable (String, Bool) async throws -> DeviceStartReceipt
    let stopDevice: @Sendable (String) async throws -> DeviceStopReceipt
    let restartDevice: @Sendable (String) async throws -> DeviceRestartReceipt
    let takeOverDevice: @Sendable (String) async throws -> DeviceTakeOverReceipt
    let deviceControl: @Sendable (String) async throws -> DeviceControlState
    let releaseDeviceControl: @Sendable (String) async throws -> DeviceControlReleaseReceipt
    let resolveDeviceModel: @Sendable (String) async throws -> DeviceModelDescriptor
    /// Downloads the model into a new temporary file and returns it; the caller removes it.
    let downloadDeviceModel: @Sendable (DeviceModelDescriptor) async throws -> URL
    let forgetDevice: @Sendable (String) async throws -> DeviceForgetReceipt
    let deleteDevice: @Sendable (String) async throws -> DeviceDeleteReceipt
    let useDevice: @Sendable (String) async throws -> DeviceUseReceipt
    let releaseDevice: @Sendable (String) async throws -> DeviceUseReleaseReceipt
    let physicalDevicePreferences: @Sendable () async throws -> PhysicalDevicePreferences
    let setPhysicalDevicePreferences: @Sendable (PhysicalDevicePreferences) async throws -> PhysicalDevicePreferences
    let sessions: @Sendable () async throws -> SessionList
    let probeSession: @Sendable (String) async throws -> SessionProbeResult
    let presentDevice: @Sendable (String) async throws -> DevicePresentationResult
    let diagnoseDeviceFrame: @Sendable (String) async throws -> DeviceShellFrameDiagnosisReport
    let repairDeviceFrame: @Sendable (String, Bool) async throws -> DeviceShellFrameRepairReport
    let deviceFold: @Sendable (String) async throws -> DeviceFoldResult
    let changeDeviceFold: @Sendable (
        String,
        DeviceFoldTarget,
        DevicePhysicalOrientation?,
        Int?
    ) async throws -> DeviceFoldChangeResult
    let changeDeviceOrientation: @Sendable (String, DevicePhysicalOrientation) async throws -> DeviceOrientationChangeResult
    let deviceRotationLock: @Sendable (String) async throws -> DeviceRotationLockResult
    let setDeviceRotationLock: @Sendable (String, Bool) async throws -> DeviceRotationLockResult
    let startCapture: @Sendable (String, CaptureKind, String?, Bool?) async throws -> CaptureResult
    let stopCapture: @Sendable (String) async throws -> CaptureResult
    let listCaptures: @Sendable (String?, CaptureKind?) async throws -> CaptureListResult
    let exportCapture: @Sendable (CaptureReference, CaptureExportOptions) async throws -> CaptureExportResult
    let readCapture: @Sendable (CaptureReference) async throws -> CaptureResult
    let importCapture: @Sendable (String) async throws -> CaptureImportResult
    let deleteCaptures: @Sendable ([String]) async throws -> CaptureDeleteResult
    let listCrashes: @Sendable (CrashListQuery) async throws -> CrashListResult
    let readCrash: @Sendable (String, CrashDetail, Duration?) async throws -> CrashReadResult
    let exportCrash: @Sendable (String, String) async throws -> CrashExportResult
    let exportDiagnostics: @Sendable (URL, String?) async throws -> DiagnosticsExport
    let quitSettings: @Sendable () async throws -> TrailQuitSettings
    let changeQuitSettings: @Sendable (Bool?, TrailQuitDevicesPolicy?) async throws -> TrailQuitSettings
    let captureSettings: @Sendable () async throws -> TrailCaptureSettings
    let changeCaptureSettings: @Sendable (Bool?, Bool?) async throws -> TrailCaptureSettings
    let platformSetup: @Sendable () async throws -> TrailPlatformSetupSnapshot
    /// Platform, build, model. The caller already has the person's `--confirm`.
    /// Platform, build, model, accepted license ids, system version.
    let startPlatformSetup: @Sendable (DevicePlatform, Bool, String?, String?, [String], String?, String?, [String]) async throws -> TrailPlatformSetupJob
    let platformSetupLicense: @Sendable (DevicePlatform, String) async throws -> TrailPlatformSetupLicenseText
    let cancelPlatformSetup: @Sendable (DevicePlatform) async throws -> TrailPlatformSetupJob?
    let detectPlatformSetup: @Sendable () async throws -> TrailPlatformSetupSnapshot
    let toolsets: @Sendable () async throws -> TrailToolsetSettings
    let setToolsets: @Sendable (Set<TrailToolset>) async throws -> TrailToolsetSettings
    let deleteCrashes: @Sendable (CrashDeletion) async throws -> CrashDeleteResult
    let toolCapabilities: @Sendable (String) async throws -> ToolCapabilityReport
    let readLogBackfill: @Sendable (
        String,
        LogBackfillScope,
        String?,
        Int,
        Int,
        LogSource?
    ) async throws -> LogBackfillResult
    /// Device, lookback seconds (nil: everything the device keeps), destination directory.
    let exportLogArchive: @Sendable (String, Int?, String) async throws -> LogArchiveExport
    let listAppDataSources: @Sendable (String, String) async throws -> AppDataSourceList
    let readAppDataContent: @Sendable (String, String, String) async throws -> AppDataContentResult
    let readAppDataTable: @Sendable (
        String, String, String, String, Int, Int, Bool
    ) async throws -> AppDataTableResult
    let applications: TrailCommandApplicationEnvironment
    let screenReader: TrailCommandScreenReaderEnvironment
    let regional: TrailCommandRegionalEnvironment
    /// Wi-Fi pairing and connection of physical devices.
    let pairing: TrailCommandDevicePairingEnvironment
    let location: TrailCommandLocationEnvironment
    let network: TrailCommandNetworkEnvironment
    let observe: TrailCommandObservationEnvironment
    let followLogs: @Sendable (String, LogBackfillScope, String?, LogSource?) async throws -> TrailCommandLogFollow
    let samplePerformance: @Sendable (String, String?, Int?) async throws -> PerformanceSample
    /// Device, detail, application filter, layers kept beside the lean default.
    let captureAccessibilityTree: @Sendable (
        String,
        AccessibilityTreeDetail,
        String?,
        Set<AccessibilityTreeLayer>
    ) async throws -> AccessibilityTreeResult
    let accessibilityHitTest: @Sendable (
        String,
        NormalizedPoint
    ) async throws -> AccessibilityHitTestResult
    let readAccessibilitySettings: @Sendable (
        String,
        AccessibilitySettingsReadMode
    ) async throws -> AccessibilitySettingsResult
    let applyAccessibilitySetting: @Sendable (
        String,
        AccessibilitySettingKey,
        String
    ) async throws -> AccessibilitySettingMutationResult
    let restoreAccessibilitySettings: @Sendable (
        String,
        [AccessibilitySettingState]
    ) async throws -> AccessibilitySettingsResult
    let restartAccessibilityService: @Sendable (String) async throws -> AccessibilityServiceRestartResult
    let setLocation: @Sendable (String, Double, Double, LocationPlace?) async throws -> LocationMutationResult
    let clearLocation: @Sendable (String) async throws -> LocationMutationResult
    let simulatorProfileCatalog: @Sendable () async throws -> TrailSimulatorProfileCatalog
    let remoteAccess: @Sendable (TrailRemoteAccessAction) async throws -> TrailRemoteAccessStatus
    let networkSharing: @Sendable () async throws -> TrailNetworkSharingStatus
    let changeNetworkSharing: @Sendable (TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus
    let startNetworkSharingInvitation: @Sendable () async throws -> TrailNetworkSharingInvitation
    /// Device, then an installed app whose bundle should be read too.
    let simulatorProfile: @Sendable (String?, String?) async throws -> TrailSimulatorProfile
    let changeSimulatorProfile: @Sendable (
        TrailSimulatorProfileChange,
        String?
    ) async throws -> TrailSimulatorProfile
    let measureSimulatorProfile: @Sendable (String, Int) async throws -> TrailSimulatorMeasurement
    let listAppPermissions: @Sendable (String, String) async throws -> AppPermissionsResult
    let setAppPermission: @Sendable (
        String,
        String,
        PermissionKind,
        PermissionStatus
    ) async throws -> AppPermissionsResult
    let resetAppPermissions: @Sendable (String, String) async throws -> AppPermissionsResult
    let detectBiometricPrompt: @Sendable (String) async throws -> BiometricPromptResult
    let biometricEnrollment: @Sendable (String) async throws -> BiometricEnrollmentResult
    let setBiometricEnrollment: @Sendable (String, Bool) async throws -> BiometricEnrollmentResult
    let respondToBiometricPrompt: @Sendable (
        String,
        BiometricMatchOutcome
    ) async throws -> BiometricMatchResult
    let readClipboard: @Sendable (String) async throws -> ClipboardReadResult
    let writeClipboard: @Sendable (String, String) async throws -> ClipboardWriteResult
    let configureNetworkProxy: @Sendable (
        String,
        NetworkProxyConfiguration
    ) async throws -> NetworkProxyConfigurationResult
    let clearNetworkProxy: @Sendable (String) async throws -> NetworkProxyClearResult
    let probeNetworkProxy: @Sendable (
        String,
        String,
        String
    ) async throws -> NetworkProxyProbeResult
    let openNetworkEvents: @Sendable (String, String) async throws -> TrailCommandNetworkEventStream
    /// Device, application, traffic, relaunch (relaunch the app when the traffic needs it to attach).
    let startNetworkTraffic: @Sendable (String, String, String?, Bool) async throws -> NetworkTrafficState
    let networkTrafficState: @Sendable (String) async throws -> NetworkTrafficState
    let reactNativeStatus: @Sendable (String, String) async throws -> ReactNativeStatus
    let reconnectReactNative: @Sendable (String, String) async throws -> ReactNativeStatus
    let stopNetworkTraffic: @Sendable (String) async throws -> NetworkTrafficState
    let microphone: @Sendable (String) async throws -> MicrophoneState
    let setMicrophone: @Sendable (String, MicrophoneSelection) async throws -> MicrophoneState
    let soundOutput: @Sendable (String) async throws -> SoundOutputState
    let changeSoundOutput: @Sendable (String, SoundOutputChange) async throws -> SoundOutputState
    let microphoneDriver: @Sendable () async throws -> MicrophoneDriverState
    let changeMicrophoneDriver: @Sendable (MicrophoneDriverAction, Bool) async throws -> MicrophoneDriverState
    let describeCamera: @Sendable (String) async throws -> CameraDescriptionResult
    let setCameraSource: @Sendable (
        String,
        CameraSourceSelection
    ) async throws -> CameraMutationResult
    let confirmCameraActive: @Sendable (String) async throws
        -> CameraActivationConfirmationResult
    let clearCamera: @Sendable (String) async throws -> CameraMutationResult
    let cameraRuntimeHealth: @Sendable (String) async throws -> CameraRuntimeHealthResult
    let hostCameras: @Sendable (String) async throws -> HostCameraCatalogResult
    let restartCameraRuntime: @Sendable (String) async throws -> CameraMutationResult
    let releaseCameraRuntime: @Sendable (String) async throws -> CameraMutationResult
    let captureCameraPreview: @Sendable (
        String,
        Int?,
        CameraPreviewFormat
    ) async throws -> CameraPreviewResult
    let readCameraCodes: @Sendable (String) async throws -> CameraCodesResult
    let openSessionHold: @Sendable (String) async throws -> TrailCommandSessionHold
    let openScreenStream: @Sendable (String) async throws -> TrailCommandScreenStream
    let screenInfo: @Sendable (String) async throws -> ScreenInfo
    let protectedScreen: @Sendable (String) async throws -> ProtectedScreenResult
    let captureScreenImage: @Sendable (String) async throws -> ScreenCapture
    let capturePerceptionSnapshot: @Sendable (String, String?) async throws -> PerceptionSnapshot
    /// The agent projection (J7: the compact text the CLI prints by default).
    /// Device, application, layers kept beside the lean default.
    let captureAgentPerceptionSnapshot: @Sendable (String, String?, Set<PerceptionLayer>) async throws -> PerceptionSnapshot
    /// Device, action, completion, scrollIntoView (J3), screen reader expectation.
    let performInput: @Sendable (
        String,
        InputAction,
        InputCompletionPolicy,
        Bool,
        ScreenReaderExpectation?
    ) async throws -> ActionReceipt
    /// Device and request: scroll until an element qualifies, or one page (J3).
    let scroll: @Sendable (String, ScrollRequest) async throws -> ScrollResult
    let waitForSynchronization: @Sendable (
        String,
        String?,
        InputCompletionPolicy,
        ObservationReference?
    ) async throws -> SynchronizationWaitResult
    /// Device, application, condition, timeout and poll (ms) (D7).
    let waitForElement: @Sendable (
        String,
        String?,
        ElementWaitCondition,
        UInt64,
        UInt64
    ) async throws -> SynchronizationWaitResult
    /// Scenario validate/run/schema.
    let scenario: TrailCLIScenarioOperations
    /// Action batches and element assertions.
    let batch: TrailCLIBatchOperations
    let currentDirectory: URL
    let readStandardInput: @Sendable () throws -> Data
    let writeFile: @Sendable (Data, URL, Bool) throws -> Void
    let waitForInterrupt: @Sendable () async -> Void
    let waitForDuration: @Sendable (Duration) async throws -> Void
    let writeStreamOutput: @Sendable (String) throws -> Void
    let writeStandardOutput: @Sendable (String) -> Void
    let writeStandardError: @Sendable (String) -> Void
    let standardErrorIsTTY: Bool
    /// The coexistence notice the client observed, handed out once (`TrailClient.takeDaemonNotice`).
    let takeDaemonNotice: @Sendable () -> DaemonCoexistence.Notice?
    /// The managed `trail` command link of this installation (`trail cli`).
    let commandLink: TrailCommandLink
    /// The feed and the app hand-off of `trail update`; tests replace it.
    var update: TrailCommandUpdateEnvironment = .live

    init(
        variables: [String: String] = [:],
        clientInstanceID: String? = nil,
        daemonStatus: @escaping @Sendable () async -> DaemonStatus,
        hostReadiness: @escaping @Sendable () async throws -> HostReadinessReport = {
            throw TrailClientError(
                code: .internal,
                message: "No host readiness operation was configured."
            )
        },
        daemonHealth: @escaping @Sendable () async throws -> DaemonHealth? = {
            throw TrailClientError(code: .internal, message: "No daemon health operation was configured.")
        },
        ensureDaemon: @escaping @Sendable () async throws -> RunningDaemon,
        shutdownDaemon: @escaping @Sendable () async throws -> DaemonShutdownResult?,
        shutdownDaemonAndDevices: @escaping @Sendable () async throws -> DaemonShutdownResult? = {
            throw TrailClientError(code: .internal, message: "No daemon and devices shutdown operation was configured.")
        },
        devices: @escaping @Sendable () async throws -> DeviceList,
        startDevice: @escaping @Sendable (String, Bool) async throws -> DeviceStartReceipt = { _, _ in
            throw TrailClientError(code: .internal, message: "No device start operation was configured.")
        },
        stopDevice: @escaping @Sendable (String) async throws -> DeviceStopReceipt = { _ in
            throw TrailClientError(code: .internal, message: "No device stop operation was configured.")
        },
        restartDevice: @escaping @Sendable (String) async throws -> DeviceRestartReceipt = { _ in
            throw TrailClientError(code: .internal, message: "No device restart operation was configured.")
        },
        takeOverDevice: @escaping @Sendable (String) async throws -> DeviceTakeOverReceipt = { _ in
            throw TrailClientError(code: .internal, message: "No device take over operation was configured.")
        },
        deviceControl: @escaping @Sendable (String) async throws -> DeviceControlState = { _ in
            throw TrailClientError(code: .internal, message: "No device control operation was configured.")
        },
        releaseDeviceControl: @escaping @Sendable (String) async throws -> DeviceControlReleaseReceipt = { _ in
            throw TrailClientError(code: .internal, message: "No device control release operation was configured.")
        },
        resolveDeviceModel: @escaping @Sendable (String) async throws -> DeviceModelDescriptor = { _ in
            throw TrailClientError(code: .internal, message: "No device model operation was configured.")
        },
        downloadDeviceModel: @escaping @Sendable (DeviceModelDescriptor) async throws -> URL = { _ in
            throw TrailClientError(code: .internal, message: "No device model download was configured.")
        },
        forgetDevice: @escaping @Sendable (String) async throws -> DeviceForgetReceipt = { _ in
            throw TrailClientError(code: .internal, message: "No device forget operation was configured.")
        },
        deleteDevice: @escaping @Sendable (String) async throws -> DeviceDeleteReceipt = { _ in
            throw TrailClientError(code: .internal, message: "No device delete operation was configured.")
        },
        useDevice: @escaping @Sendable (String) async throws -> DeviceUseReceipt = { _ in
            throw TrailClientError(code: .internal, message: "No device use operation was configured.")
        },
        releaseDevice: @escaping @Sendable (String) async throws -> DeviceUseReleaseReceipt = { _ in
            throw TrailClientError(code: .internal, message: "No device release operation was configured.")
        },
        physicalDevicePreferences: @escaping @Sendable () async throws -> PhysicalDevicePreferences = {
            throw TrailClientError(code: .internal, message: "No physical device preferences operation was configured.")
        },
        setPhysicalDevicePreferences: @escaping @Sendable (PhysicalDevicePreferences) async throws -> PhysicalDevicePreferences = { _ in
            throw TrailClientError(code: .internal, message: "No physical device preferences operation was configured.")
        },
        sessions: @escaping @Sendable () async throws -> SessionList,
        probeSession: @escaping @Sendable (String) async throws -> SessionProbeResult,
        presentDevice: @escaping @Sendable (
            String
        ) async throws -> DevicePresentationResult = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No device presentation operation was configured."
            )
        },
        diagnoseDeviceFrame: @escaping @Sendable (
            String
        ) async throws -> DeviceShellFrameDiagnosisReport = { _ in
            throw TrailClientError(code: .internal, message: "No device frame diagnosis was configured.")
        },
        repairDeviceFrame: @escaping @Sendable (
            String,
            Bool
        ) async throws -> DeviceShellFrameRepairReport = { _, _ in
            throw TrailClientError(code: .internal, message: "No device frame repair was configured.")
        },
        deviceFold: @escaping @Sendable (String) async throws -> DeviceFoldResult = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No device fold read operation was configured."
            )
        },
        changeDeviceFold: @escaping @Sendable (
            String,
            DeviceFoldTarget,
            DevicePhysicalOrientation?,
            Int?
        ) async throws -> DeviceFoldChangeResult = { _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No device fold change operation was configured."
            )
        },
        changeDeviceOrientation: @escaping @Sendable (
            String,
            DevicePhysicalOrientation
        ) async throws -> DeviceOrientationChangeResult = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No device orientation change operation was configured."
            )
        },
        deviceRotationLock: @escaping @Sendable (String) async throws -> DeviceRotationLockResult = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No device rotation lock read operation was configured."
            )
        },
        setDeviceRotationLock: @escaping @Sendable (String, Bool) async throws -> DeviceRotationLockResult = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No device rotation lock change operation was configured."
            )
        },
        startCapture: @escaping @Sendable (String, CaptureKind, String?, Bool?) async throws -> CaptureResult = { _, _, _, _ in
            throw TrailClientError(code: .internal, message: "No Capture start operation was configured.")
        },
        stopCapture: @escaping @Sendable (String) async throws -> CaptureResult = { _ in
            throw TrailClientError(code: .internal, message: "No Capture stop operation was configured.")
        },
        listCaptures: @escaping @Sendable (String?, CaptureKind?) async throws -> CaptureListResult = { _, _ in
            throw TrailClientError(code: .internal, message: "No Capture list operation was configured.")
        },
        exportCapture: @escaping @Sendable (CaptureReference, CaptureExportOptions) async throws -> CaptureExportResult = { _, _ in
            throw TrailClientError(code: .internal, message: "No Capture export operation was configured.")
        },
        readCapture: @escaping @Sendable (CaptureReference) async throws -> CaptureResult = { _ in
            throw TrailClientError(code: .internal, message: "No Capture read operation was configured.")
        },
        importCapture: @escaping @Sendable (String) async throws -> CaptureImportResult = { _ in
            throw TrailClientError(code: .internal, message: "No Capture import operation was configured.")
        },
        deleteCaptures: @escaping @Sendable ([String]) async throws -> CaptureDeleteResult = { _ in
            throw TrailClientError(code: .internal, message: "No Capture delete operation was configured.")
        },
        listCrashes: @escaping @Sendable (CrashListQuery) async throws -> CrashListResult = { _ in
            throw TrailClientError(code: .internal, message: "No crash list operation was configured.")
        },
        readCrash: @escaping @Sendable (String, CrashDetail, Duration?) async throws -> CrashReadResult = { _, _, _ in
            throw TrailClientError(code: .internal, message: "No crash read operation was configured.")
        },
        exportDiagnostics: @escaping @Sendable (URL, String?) async throws -> DiagnosticsExport = { _, _ in
            throw TrailClientError(code: .internal, message: "No diagnostics export was configured.")
        },
        quitSettings: @escaping @Sendable () async throws -> TrailQuitSettings = {
            throw TrailClientError(code: .internal, message: "No quit settings read was configured.")
        },
        changeQuitSettings: @escaping @Sendable (Bool?, TrailQuitDevicesPolicy?) async throws -> TrailQuitSettings = { _, _ in
            throw TrailClientError(code: .internal, message: "No quit settings change was configured.")
        },
        captureSettings: @escaping @Sendable () async throws -> TrailCaptureSettings = {
            throw TrailClientError(code: .internal, message: "No capture settings read was configured.")
        },
        changeCaptureSettings: @escaping @Sendable (Bool?, Bool?) async throws -> TrailCaptureSettings = { _, _ in
            throw TrailClientError(code: .internal, message: "No capture settings change was configured.")
        },
        platformSetup: @escaping @Sendable () async throws -> TrailPlatformSetupSnapshot = {
            throw TrailClientError(code: .internal, message: "No platform setup read was configured.")
        },
        startPlatformSetup: @escaping @Sendable (DevicePlatform, Bool, String?, String?, [String], String?, String?, [String]) async throws -> TrailPlatformSetupJob = { _, _, _, _, _, _, _, _ in
            throw TrailClientError(code: .internal, message: "No platform setup start was configured.")
        },
        platformSetupLicense: @escaping @Sendable (DevicePlatform, String) async throws -> TrailPlatformSetupLicenseText = { _, _ in
            throw TrailClientError(code: .internal, message: "No platform setup license read was configured.")
        },
        cancelPlatformSetup: @escaping @Sendable (DevicePlatform) async throws -> TrailPlatformSetupJob? = { _ in
            throw TrailClientError(code: .internal, message: "No platform setup cancel was configured.")
        },
        detectPlatformSetup: @escaping @Sendable () async throws -> TrailPlatformSetupSnapshot = {
            throw TrailClientError(code: .internal, message: "No platform setup detection was configured.")
        },
        toolsets: @escaping @Sendable () async throws -> TrailToolsetSettings = {
            throw TrailClientError(code: .internal, message: "No toolsets read was configured.")
        },
        setToolsets: @escaping @Sendable (Set<TrailToolset>) async throws -> TrailToolsetSettings = { _ in
            throw TrailClientError(code: .internal, message: "No toolsets change was configured.")
        },
        exportCrash: @escaping @Sendable (String, String) async throws -> CrashExportResult = { _, _ in
            throw TrailClientError(code: .internal, message: "No crash export operation was configured.")
        },
        deleteCrashes: @escaping @Sendable (CrashDeletion) async throws -> CrashDeleteResult = { _ in
            throw TrailClientError(code: .internal, message: "No crash delete operation was configured.")
        },
        toolCapabilities: @escaping @Sendable (String) async throws -> ToolCapabilityReport = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No Tool capability operation was configured."
            )
        },
        readLogBackfill: @escaping @Sendable (
            String,
            LogBackfillScope,
            String?,
            Int,
            Int,
            LogSource?
        ) async throws -> LogBackfillResult = { _, _, _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No log backfill operation was configured."
            )
        },
        exportLogArchive: @escaping @Sendable (String, Int?, String) async throws -> LogArchiveExport = { _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No log archive export operation was configured."
            )
        },
        listAppDataSources: @escaping @Sendable (String, String) async throws -> AppDataSourceList = { _, _ in
            throw TrailClientError(code: .internal, message: "No App Data source operation was configured.")
        },
        readAppDataContent: @escaping @Sendable (String, String, String) async throws -> AppDataContentResult = { _, _, _ in
            throw TrailClientError(code: .internal, message: "No App Data content operation was configured.")
        },
        readAppDataTable: @escaping @Sendable (
            String, String, String, String, Int, Int, Bool
        ) async throws -> AppDataTableResult = { _, _, _, _, _, _, _ in
            throw TrailClientError(code: .internal, message: "No App Data table operation was configured.")
        },
        applications: TrailCommandApplicationEnvironment = .unavailable,
        screenReader: TrailCommandScreenReaderEnvironment = .unavailable,
        regional: TrailCommandRegionalEnvironment = .unavailable,
        pairing: TrailCommandDevicePairingEnvironment = .unavailable,
        location: TrailCommandLocationEnvironment = .unavailable,
        network: TrailCommandNetworkEnvironment = .unavailable,
        observe: TrailCommandObservationEnvironment = .unavailable,
        followLogs: @escaping @Sendable (
            String,
            LogBackfillScope,
            String?,
            LogSource?
        ) async throws -> TrailCommandLogFollow = { _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No log follow operation was configured."
            )
        },
        samplePerformance: @escaping @Sendable (
            String,
            String?,
            Int?
        ) async throws -> PerformanceSample = { _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No performance sample operation was configured."
            )
        },
        captureAccessibilityTree: @escaping @Sendable (
            String,
            AccessibilityTreeDetail,
            String?,
            Set<AccessibilityTreeLayer>
        ) async throws -> AccessibilityTreeResult = { _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No accessibility tree operation was configured."
            )
        },
        accessibilityHitTest: @escaping @Sendable (
            String,
            NormalizedPoint
        ) async throws -> AccessibilityHitTestResult = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No accessibility hit-test operation was configured."
            )
        },
        readAccessibilitySettings: @escaping @Sendable (
            String,
            AccessibilitySettingsReadMode
        ) async throws -> AccessibilitySettingsResult = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No accessibility settings read operation was configured."
            )
        },
        applyAccessibilitySetting: @escaping @Sendable (
            String,
            AccessibilitySettingKey,
            String
        ) async throws -> AccessibilitySettingMutationResult = { _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No accessibility setting mutation was configured."
            )
        },
        restoreAccessibilitySettings: @escaping @Sendable (
            String,
            [AccessibilitySettingState]
        ) async throws -> AccessibilitySettingsResult = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No accessibility settings restore was configured."
            )
        },
        restartAccessibilityService: @escaping @Sendable (
            String
        ) async throws -> AccessibilityServiceRestartResult = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No accessibility service restart was configured."
            )
        },
        setLocation: @escaping @Sendable (
            String,
            Double,
            Double,
            LocationPlace?
        ) async throws -> LocationMutationResult = { _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No Location set operation was configured."
            )
        },
        clearLocation: @escaping @Sendable (String) async throws -> LocationMutationResult = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No Location clear operation was configured."
            )
        },
        remoteAccess: @escaping @Sendable (TrailRemoteAccessAction) async throws
            -> TrailRemoteAccessStatus = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No remote access operation was configured."
            )
        },
        networkSharing: @escaping @Sendable () async throws -> TrailNetworkSharingStatus = {
            throw TrailClientError(code: .internal, message: "No network sharing read was configured.")
        },
        changeNetworkSharing: @escaping @Sendable (TrailNetworkSharingChange) async throws
            -> TrailNetworkSharingStatus = { _ in
            throw TrailClientError(code: .internal, message: "No network sharing change was configured.")
        },
        startNetworkSharingInvitation: @escaping @Sendable () async throws -> TrailNetworkSharingInvitation = {
            throw TrailClientError(code: .internal, message: "No network sharing invitation was configured.")
        },
        simulatorProfileCatalog: @escaping @Sendable () async throws
            -> TrailSimulatorProfileCatalog = {
            throw TrailClientError(
                code: .internal,
                message: "No Simulator profile catalog operation was configured."
            )
        },
        simulatorProfile: @escaping @Sendable (String?, String?) async throws
            -> TrailSimulatorProfile = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No Simulator profile read operation was configured."
            )
        },
        changeSimulatorProfile: @escaping @Sendable (
            TrailSimulatorProfileChange,
            String?
        ) async throws -> TrailSimulatorProfile = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No Simulator profile change operation was configured."
            )
        },
        measureSimulatorProfile: @escaping @Sendable (
            String,
            Int
        ) async throws -> TrailSimulatorMeasurement = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No Simulator measurement operation was configured."
            )
        },
        listAppPermissions: @escaping @Sendable (
            String,
            String
        ) async throws -> AppPermissionsResult = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No permission list operation was configured."
            )
        },
        setAppPermission: @escaping @Sendable (
            String,
            String,
            PermissionKind,
            PermissionStatus
        ) async throws -> AppPermissionsResult = { _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No permission set operation was configured."
            )
        },
        resetAppPermissions: @escaping @Sendable (
            String,
            String
        ) async throws -> AppPermissionsResult = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No permission reset operation was configured."
            )
        },
        detectBiometricPrompt: @escaping @Sendable (
            String
        ) async throws -> BiometricPromptResult = { _ in
            throw TrailClientError(code: .internal, message: "No biometric prompt operation was configured.")
        },
        biometricEnrollment: @escaping @Sendable (
            String
        ) async throws -> BiometricEnrollmentResult = { _ in
            throw TrailClientError(code: .internal, message: "No biometric enrollment read was configured.")
        },
        setBiometricEnrollment: @escaping @Sendable (
            String,
            Bool
        ) async throws -> BiometricEnrollmentResult = { _, _ in
            throw TrailClientError(code: .internal, message: "No biometric enrollment mutation was configured.")
        },
        respondToBiometricPrompt: @escaping @Sendable (
            String,
            BiometricMatchOutcome
        ) async throws -> BiometricMatchResult = { _, _ in
            throw TrailClientError(code: .internal, message: "No biometric response was configured.")
        },
        readClipboard: @escaping @Sendable (
            String
        ) async throws -> ClipboardReadResult = { _ in
            throw TrailClientError(code: .internal, message: "No clipboard read operation was configured.")
        },
        writeClipboard: @escaping @Sendable (
            String,
            String
        ) async throws -> ClipboardWriteResult = { _, _ in
            throw TrailClientError(code: .internal, message: "No clipboard write operation was configured.")
        },
        configureNetworkProxy: @escaping @Sendable (
            String,
            NetworkProxyConfiguration
        ) async throws -> NetworkProxyConfigurationResult = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No Network configuration operation was configured."
            )
        },
        clearNetworkProxy: @escaping @Sendable (String) async throws -> NetworkProxyClearResult = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No Network clear operation was configured."
            )
        },
        probeNetworkProxy: @escaping @Sendable (
            String,
            String,
            String
        ) async throws -> NetworkProxyProbeResult = { _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No Network probe operation was configured."
            )
        },
        openNetworkEvents: @escaping @Sendable (
            String,
            String
        ) async throws -> TrailCommandNetworkEventStream = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No Network live event operation was configured."
            )
        },
        startNetworkTraffic: @escaping @Sendable (
            String,
            String,
            String?,
            Bool
        ) async throws -> NetworkTrafficState = { _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No Network capture start operation was configured."
            )
        },
        networkTrafficState: @escaping @Sendable (String) async throws -> NetworkTrafficState = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No Network capture state operation was configured."
            )
        },
        reactNativeStatus: @escaping @Sendable (String, String) async throws -> ReactNativeStatus = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No React Native status operation was configured."
            )
        },
        reconnectReactNative: @escaping @Sendable (String, String) async throws -> ReactNativeStatus = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No React Native reconnect operation was configured."
            )
        },
        stopNetworkTraffic: @escaping @Sendable (String) async throws -> NetworkTrafficState = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No Network capture stop operation was configured."
            )
        },
        microphone: @escaping @Sendable (String) async throws -> MicrophoneState = { _ in
            throw TrailClientError(code: .internal, message: "No microphone read operation was configured.")
        },
        setMicrophone: @escaping @Sendable (String, MicrophoneSelection) async throws -> MicrophoneState = { _, _ in
            throw TrailClientError(code: .internal, message: "No microphone change operation was configured.")
        },
        soundOutput: @escaping @Sendable (String) async throws -> SoundOutputState = { _ in
            throw TrailClientError(code: .internal, message: "No sound output read operation was configured.")
        },
        changeSoundOutput: @escaping @Sendable (String, SoundOutputChange) async throws -> SoundOutputState = { _, _ in
            throw TrailClientError(code: .internal, message: "No sound output change operation was configured.")
        },
        microphoneDriver: @escaping @Sendable () async throws -> MicrophoneDriverState = {
            throw TrailClientError(code: .internal, message: "No microphone driver read operation was configured.")
        },
        changeMicrophoneDriver: @escaping @Sendable (MicrophoneDriverAction, Bool) async throws -> MicrophoneDriverState = { _, _ in
            throw TrailClientError(code: .internal, message: "No microphone driver change operation was configured.")
        },
        describeCamera: @escaping @Sendable (String) async throws -> CameraDescriptionResult = { _ in
            throw TrailClientError(code: .internal, message: "No Camera describe operation was configured.")
        },
        setCameraSource: @escaping @Sendable (
            String,
            CameraSourceSelection
        ) async throws -> CameraMutationResult = { _, _ in
            throw TrailClientError(code: .internal, message: "No Camera set operation was configured.")
        },
        confirmCameraActive: @escaping @Sendable (String) async throws
            -> CameraActivationConfirmationResult = { _ in
            throw TrailClientError(code: .internal, message: "No Camera confirm operation was configured.")
        },
        clearCamera: @escaping @Sendable (String) async throws -> CameraMutationResult = { _ in
            throw TrailClientError(code: .internal, message: "No Camera clear operation was configured.")
        },
        cameraRuntimeHealth: @escaping @Sendable (String) async throws
            -> CameraRuntimeHealthResult = { _ in
            throw TrailClientError(code: .internal, message: "No Camera health operation was configured.")
        },
        hostCameras: @escaping @Sendable (String) async throws -> HostCameraCatalogResult = { _ in
            throw TrailClientError(code: .internal, message: "No host camera operation was configured.")
        },
        restartCameraRuntime: @escaping @Sendable (String) async throws
            -> CameraMutationResult = { _ in
            throw TrailClientError(code: .internal, message: "No Camera restart operation was configured.")
        },
        releaseCameraRuntime: @escaping @Sendable (String) async throws
            -> CameraMutationResult = { _ in
            throw TrailClientError(code: .internal, message: "No Camera release operation was configured.")
        },
        captureCameraPreview: @escaping @Sendable (
            String,
            Int?,
            CameraPreviewFormat
        ) async throws -> CameraPreviewResult = { _, _, _ in
            throw TrailClientError(code: .internal, message: "No Camera preview operation was configured.")
        },
        readCameraCodes: @escaping @Sendable (String) async throws -> CameraCodesResult = { _ in
            throw TrailClientError(code: .internal, message: "No Camera code read operation was configured.")
        },
        openSessionHold: @escaping @Sendable (String) async throws -> TrailCommandSessionHold,
        openScreenStream: @escaping @Sendable (String) async throws -> TrailCommandScreenStream = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No screen-stream operation was configured."
            )
        },
        screenInfo: @escaping @Sendable (String) async throws -> ScreenInfo = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No screen-info operation was configured."
            )
        },
        protectedScreen: @escaping @Sendable (String) async throws -> ProtectedScreenResult = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No protected-screen operation was configured."
            )
        },
        captureScreenImage: @escaping @Sendable (String) async throws -> ScreenCapture = { _ in
            throw TrailClientError(
                code: .internal,
                message: "No screen image operation was configured."
            )
        },
        capturePerceptionSnapshot: @escaping @Sendable (String, String?) async throws -> PerceptionSnapshot = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No perception operation was configured."
            )
        },
        captureAgentPerceptionSnapshot: @escaping @Sendable (
            String,
            String?,
            Set<PerceptionLayer>
        ) async throws -> PerceptionSnapshot = { _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No perception operation was configured."
            )
        },
        performInput: @escaping @Sendable (
            String,
            InputAction,
            InputCompletionPolicy,
            Bool,
            ScreenReaderExpectation?
        ) async throws -> ActionReceipt = { _, _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No input operation was configured."
            )
        },
        scroll: @escaping @Sendable (String, ScrollRequest) async throws -> ScrollResult = { _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No scroll operation was configured."
            )
        },
        waitForSynchronization: @escaping @Sendable (
            String,
            String?,
            InputCompletionPolicy,
            ObservationReference?
        ) async throws -> SynchronizationWaitResult = { _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No synchronization wait operation was configured."
            )
        },
        waitForElement: @escaping @Sendable (
            String,
            String?,
            ElementWaitCondition,
            UInt64,
            UInt64
        ) async throws -> SynchronizationWaitResult = { _, _, _, _, _ in
            throw TrailClientError(
                code: .internal,
                message: "No element wait operation was configured."
            )
        },
        scenario: TrailCLIScenarioOperations = .unconfigured,
        batch: TrailCLIBatchOperations = .unconfigured,
        currentDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        readStandardInput: @escaping @Sendable () throws -> Data = {
            FileHandle.standardInput.readDataToEndOfFile()
        },
        writeFile: @escaping @Sendable (Data, URL, Bool) throws -> Void = { data, destination, overwrite in
            try TrailScreenshotFile.write(data, to: destination, overwrite: overwrite)
        },
        waitForInterrupt: @escaping @Sendable () async -> Void,
        waitForDuration: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        },
        writeStreamOutput: (@Sendable (String) throws -> Void)? = nil,
        writeStandardOutput: @escaping @Sendable (String) -> Void,
        writeStandardError: @escaping @Sendable (String) -> Void,
        standardErrorIsTTY: Bool = false,
        takeDaemonNotice: @escaping @Sendable () -> DaemonCoexistence.Notice? = { nil },
        commandLink: TrailCommandLink? = nil
    ) {
        self.commandLink = commandLink ?? TrailCommandLink(environment: variables)
        self.variables = variables
        self.clientInstanceID = clientInstanceID
        self.daemonStatus = daemonStatus
        self.hostReadiness = hostReadiness
        self.daemonHealth = daemonHealth
        self.ensureDaemon = ensureDaemon
        self.shutdownDaemon = shutdownDaemon
        self.shutdownDaemonAndDevices = shutdownDaemonAndDevices
        self.devices = devices
        self.startDevice = startDevice
        self.stopDevice = stopDevice
        self.restartDevice = restartDevice
        self.takeOverDevice = takeOverDevice
        self.deviceControl = deviceControl
        self.releaseDeviceControl = releaseDeviceControl
        self.resolveDeviceModel = resolveDeviceModel
        self.downloadDeviceModel = downloadDeviceModel
        self.forgetDevice = forgetDevice
        self.deleteDevice = deleteDevice
        self.useDevice = useDevice
        self.releaseDevice = releaseDevice
        self.physicalDevicePreferences = physicalDevicePreferences
        self.setPhysicalDevicePreferences = setPhysicalDevicePreferences
        self.sessions = sessions
        self.probeSession = probeSession
        self.presentDevice = presentDevice
        self.diagnoseDeviceFrame = diagnoseDeviceFrame
        self.repairDeviceFrame = repairDeviceFrame
        self.deviceFold = deviceFold
        self.changeDeviceFold = changeDeviceFold
        self.changeDeviceOrientation = changeDeviceOrientation
        self.deviceRotationLock = deviceRotationLock
        self.setDeviceRotationLock = setDeviceRotationLock
        self.startCapture = startCapture
        self.stopCapture = stopCapture
        self.listCaptures = listCaptures
        self.exportCapture = exportCapture
        self.readCapture = readCapture
        self.importCapture = importCapture
        self.deleteCaptures = deleteCaptures
        self.listCrashes = listCrashes
        self.readCrash = readCrash
        self.exportCrash = exportCrash
        self.exportDiagnostics = exportDiagnostics
        self.quitSettings = quitSettings
        self.changeQuitSettings = changeQuitSettings
        self.captureSettings = captureSettings
        self.changeCaptureSettings = changeCaptureSettings
        self.platformSetup = platformSetup
        self.startPlatformSetup = startPlatformSetup
        self.platformSetupLicense = platformSetupLicense
        self.cancelPlatformSetup = cancelPlatformSetup
        self.detectPlatformSetup = detectPlatformSetup
        self.toolsets = toolsets
        self.setToolsets = setToolsets
        self.deleteCrashes = deleteCrashes
        self.toolCapabilities = toolCapabilities
        self.readLogBackfill = readLogBackfill
        self.exportLogArchive = exportLogArchive
        self.listAppDataSources = listAppDataSources
        self.readAppDataContent = readAppDataContent
        self.readAppDataTable = readAppDataTable
        self.applications = applications
        self.screenReader = screenReader
        self.regional = regional
        self.pairing = pairing
        self.location = location
        self.network = network
        self.observe = observe
        self.followLogs = followLogs
        self.samplePerformance = samplePerformance
        self.captureAccessibilityTree = captureAccessibilityTree
        self.accessibilityHitTest = accessibilityHitTest
        self.readAccessibilitySettings = readAccessibilitySettings
        self.applyAccessibilitySetting = applyAccessibilitySetting
        self.restoreAccessibilitySettings = restoreAccessibilitySettings
        self.restartAccessibilityService = restartAccessibilityService
        self.setLocation = setLocation
        self.clearLocation = clearLocation
        self.simulatorProfileCatalog = simulatorProfileCatalog
        self.remoteAccess = remoteAccess
        self.networkSharing = networkSharing
        self.changeNetworkSharing = changeNetworkSharing
        self.startNetworkSharingInvitation = startNetworkSharingInvitation
        self.simulatorProfile = simulatorProfile
        self.changeSimulatorProfile = changeSimulatorProfile
        self.measureSimulatorProfile = measureSimulatorProfile
        self.listAppPermissions = listAppPermissions
        self.setAppPermission = setAppPermission
        self.resetAppPermissions = resetAppPermissions
        self.detectBiometricPrompt = detectBiometricPrompt
        self.biometricEnrollment = biometricEnrollment
        self.setBiometricEnrollment = setBiometricEnrollment
        self.respondToBiometricPrompt = respondToBiometricPrompt
        self.readClipboard = readClipboard
        self.writeClipboard = writeClipboard
        self.configureNetworkProxy = configureNetworkProxy
        self.clearNetworkProxy = clearNetworkProxy
        self.probeNetworkProxy = probeNetworkProxy
        self.openNetworkEvents = openNetworkEvents
        self.startNetworkTraffic = startNetworkTraffic
        self.networkTrafficState = networkTrafficState
        self.reactNativeStatus = reactNativeStatus
        self.reconnectReactNative = reconnectReactNative
        self.stopNetworkTraffic = stopNetworkTraffic
        self.microphone = microphone
        self.setMicrophone = setMicrophone
        self.soundOutput = soundOutput
        self.changeSoundOutput = changeSoundOutput
        self.microphoneDriver = microphoneDriver
        self.changeMicrophoneDriver = changeMicrophoneDriver
        self.describeCamera = describeCamera
        self.setCameraSource = setCameraSource
        self.confirmCameraActive = confirmCameraActive
        self.clearCamera = clearCamera
        self.cameraRuntimeHealth = cameraRuntimeHealth
        self.hostCameras = hostCameras
        self.restartCameraRuntime = restartCameraRuntime
        self.releaseCameraRuntime = releaseCameraRuntime
        self.captureCameraPreview = captureCameraPreview
        self.readCameraCodes = readCameraCodes
        self.openSessionHold = openSessionHold
        self.openScreenStream = openScreenStream
        self.screenInfo = screenInfo
        self.protectedScreen = protectedScreen
        self.captureScreenImage = captureScreenImage
        self.capturePerceptionSnapshot = capturePerceptionSnapshot
        self.captureAgentPerceptionSnapshot = captureAgentPerceptionSnapshot
        self.performInput = performInput
        self.scroll = scroll
        self.waitForSynchronization = waitForSynchronization
        self.waitForElement = waitForElement
        self.scenario = scenario
        self.batch = batch
        self.currentDirectory = currentDirectory
        self.readStandardInput = readStandardInput
        self.writeFile = writeFile
        self.waitForInterrupt = waitForInterrupt
        self.waitForDuration = waitForDuration
        self.writeStreamOutput = writeStreamOutput ?? { value in
            writeStandardOutput(value)
        }
        self.writeStandardOutput = writeStandardOutput
        self.writeStandardError = writeStandardError
        self.standardErrorIsTTY = standardErrorIsTTY
        self.takeDaemonNotice = takeDaemonNotice
    }

    static func live(
        client: TrailClient = TrailClient(identity: ClientIdentityDetector.currentCLI()),
        variables: [String: String] = ProcessInfo.processInfo.environment
    ) -> Self {
        Self(
            variables: variables,
            clientInstanceID: client.clientInstanceID,
            daemonStatus: { await client.daemonStatus() },
            hostReadiness: { try await client.hostReadiness() },
            daemonHealth: { try await client.daemonHealth() },
            ensureDaemon: { try await client.ensureDaemon() },
            shutdownDaemon: { try await client.shutdownDaemon() },
            shutdownDaemonAndDevices: { try await client.shutdownDaemonAndDevices() },
            devices: { try await client.devices() },
            startDevice: { try await client.startDevice(deviceID: $0, coldBoot: $1) },
            stopDevice: { try await client.stopDevice(deviceID: $0) },
            restartDevice: { try await client.restartDevice(deviceID: $0) },
            takeOverDevice: { try await client.takeOverDevice(deviceID: $0) },
            deviceControl: { try await client.deviceControl(deviceID: $0) },
            releaseDeviceControl: { try await client.releaseDeviceControl(deviceID: $0) },
            resolveDeviceModel: { try await client.resolveDeviceModel(deviceID: $0) },
            downloadDeviceModel: { try await client.downloadDeviceModel($0) },
            forgetDevice: { try await client.forgetDevice(deviceID: $0) },
            deleteDevice: { try await client.deleteDevice(deviceID: $0) },
            useDevice: { try await client.useDevice(deviceID: $0) },
            releaseDevice: { try await client.releaseDevice(deviceID: $0) },
            physicalDevicePreferences: { try await client.physicalDevicePreferences() },
            setPhysicalDevicePreferences: { try await client.setPhysicalDevicePreferences($0) },
            sessions: { try await client.sessions() },
            probeSession: { try await client.probeSession(deviceID: $0) },
            presentDevice: { try await client.presentDevice(deviceID: $0) },
            diagnoseDeviceFrame: { try await client.diagnoseDeviceFrame(deviceID: $0) },
            repairDeviceFrame: { try await client.repairDeviceFrame(deviceID: $0, confirm: $1) },
            deviceFold: { try await client.deviceFold(deviceID: $0) },
            changeDeviceFold: { deviceID, target, orientation, sweep in
                try await client.changeDeviceFold(
                    deviceID: deviceID,
                    target: target,
                    orientation: orientation,
                    sweepMilliseconds: sweep
                )
            },
            changeDeviceOrientation: { try await client.changeDeviceOrientation(deviceID: $0, orientation: $1) },
            deviceRotationLock: { try await client.deviceRotationLock(deviceID: $0) },
            setDeviceRotationLock: { try await client.setDeviceRotationLock(deviceID: $0, automatic: $1) },
            startCapture: { try await client.startCapture(deviceID: $0, kind: $1, applicationID: $2, deviceSound: $3) },
            stopCapture: { try await client.stopCapture(captureID: $0) },
            listCaptures: { try await client.listCaptures(deviceID: $0, kind: $1) },
            exportCapture: { try await client.exportCapture($0, options: $1) },
            readCapture: { try await client.readCapture($0) },
            importCapture: { try await client.importCapture(path: $0) },
            deleteCaptures: { try await client.deleteCaptures(captureIDs: $0) },
            listCrashes: { try await client.listCrashes($0) },
            readCrash: { try await client.readCrash($0, detail: $1, wait: $2) },
            exportDiagnostics: { try await client.exportDiagnostics(to: $0, note: $1) },
            quitSettings: { try await client.quitSettings() },
            changeQuitSettings: { try await client.changeQuitSettings(keepInMenuBar: $0, devicesOnQuit: $1) },
            captureSettings: { try await client.captureSettings() },
            changeCaptureSettings: {
                try await client.changeCaptureSettings(recordsDeviceSound: $0, soundReminderSuppressed: $1)
            },
            platformSetup: { try await client.platformSetup() },
            startPlatformSetup: {
                try await client.startPlatformSetup(
                    platform: $0, confirm: $1, build: $2, model: $3, acceptedLicenses: $4, systemVersion: $5, deviceName: $6,
                    components: $7
                )
            },
            platformSetupLicense: { try await client.platformSetupLicense(platform: $0, id: $1) },
            cancelPlatformSetup: { try await client.cancelPlatformSetup(platform: $0) },
            detectPlatformSetup: { try await client.detectPlatformSetup() },
            toolsets: { try await client.toolsets() },
            setToolsets: { try await client.setToolsets($0) },
            exportCrash: { try await client.exportCrash($0, directory: $1) },
            deleteCrashes: { try await client.deleteCrashes($0) },
            toolCapabilities: { try await client.toolCapabilities(deviceID: $0) },
            readLogBackfill: { deviceID, scope, applicationID, limit, lookbackSeconds, source in
                try await client.readLogBackfill(
                    deviceID: deviceID,
                    scope: scope,
                    applicationID: applicationID,
                    limit: limit,
                    lookbackSeconds: lookbackSeconds,
                    source: source
                )
            },
            exportLogArchive: { deviceID, lookbackSeconds, destinationDirectory in
                try await client.exportLogArchive(
                    deviceID: deviceID,
                    lookbackSeconds: lookbackSeconds,
                    destinationDirectory: destinationDirectory
                )
            },
            listAppDataSources: { deviceID, applicationID in
                try await client.listAppDataSources(deviceID: deviceID, applicationID: applicationID)
            },
            readAppDataContent: { deviceID, applicationID, sourceID in
                try await client.readAppDataContent(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    sourceID: sourceID
                )
            },
            readAppDataTable: { deviceID, applicationID, sourceID, table, offset, limit, includeInternal in
                try await client.readAppDataTable(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    sourceID: sourceID,
                    table: table,
                    offset: offset,
                    limit: limit,
                    includeInternal: includeInternal
                )
            },
            applications: .live(client: client),
            screenReader: .live(client: client),
            regional: .live(client: client),
            pairing: .live(client: client),
            location: .live(client: client),
            network: .live(client: client),
            observe: .live(client: client),
            followLogs: { deviceID, scope, applicationID, source in
                let follow = try await client.followLogs(
                    deviceID: deviceID,
                    scope: scope,
                    applicationID: applicationID,
                    source: source
                )
                return TrailCommandLogFollow(
                    opened: follow.opened,
                    events: follow.events,
                    close: { try await follow.close() }
                )
            },
            samplePerformance: { deviceID, applicationID, processID in
                try await client.samplePerformance(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    processID: processID
                )
            },
            captureAccessibilityTree: { deviceID, detail, applicationID, include in
                try await client.captureAccessibilityTree(
                    deviceID: deviceID,
                    detail: detail,
                    applicationID: applicationID,
                    include: include
                )
            },
            accessibilityHitTest: { deviceID, point in
                try await client.accessibilityHitTest(deviceID: deviceID, point: point)
            },
            readAccessibilitySettings: { deviceID, mode in
                try await client.accessibilitySettings(deviceID: deviceID, mode: mode)
            },
            applyAccessibilitySetting: { deviceID, key, value in
                try await client.applyAccessibilitySetting(
                    deviceID: deviceID,
                    key: key,
                    value: value
                )
            },
            restoreAccessibilitySettings: { deviceID, settings in
                try await client.restoreAccessibilitySettings(
                    deviceID: deviceID,
                    settings: settings
                )
            },
            restartAccessibilityService: { try await client.restartAccessibilityService(deviceID: $0) },
            setLocation: { deviceID, latitude, longitude, place in
                try await client.setLocation(
                    deviceID: deviceID,
                    latitude: latitude,
                    longitude: longitude,
                    place: place
                )
            },
            clearLocation: { try await client.clearLocation(deviceID: $0) },
            remoteAccess: {
                // The CLI prints the pending requests and their codes to a person: that is the
                // approval being shown, so the device may reveal its code.
                await client.markingPendingRequestsShown(try await client.performRemoteAccess($0))
            },
            networkSharing: { try await client.networkSharing() },
            changeNetworkSharing: { try await client.changeNetworkSharing($0) },
            startNetworkSharingInvitation: { try await client.startNetworkSharingInvitation() },
            simulatorProfileCatalog: { try await client.simulatorProfileCatalog() },
            simulatorProfile: { try await client.simulatorProfile(deviceID: $0, bundleID: $1) },
            changeSimulatorProfile: { change, deviceID in
                try await client.changeSimulatorProfile(change, deviceID: deviceID)
            },
            measureSimulatorProfile: { deviceID, topCount in
                try await client.measureSimulatorProfile(deviceID: deviceID, topCount: topCount)
            },
            listAppPermissions: { deviceID, bundleID in
                try await client.listAppPermissions(deviceID: deviceID, bundleID: bundleID)
            },
            setAppPermission: { deviceID, bundleID, kind, status in
                try await client.setAppPermission(
                    deviceID: deviceID,
                    bundleID: bundleID,
                    kind: kind,
                    status: status
                )
            },
            resetAppPermissions: { deviceID, bundleID in
                try await client.resetAppPermissions(deviceID: deviceID, bundleID: bundleID)
            },
            detectBiometricPrompt: { try await client.detectBiometricPrompt(deviceID: $0) },
            biometricEnrollment: { try await client.biometricEnrollment(deviceID: $0) },
            setBiometricEnrollment: { deviceID, enrolled in
                try await client.setBiometricEnrollment(deviceID: deviceID, enrolled: enrolled)
            },
            respondToBiometricPrompt: { deviceID, outcome in
                try await client.respondToBiometricPrompt(deviceID: deviceID, outcome: outcome)
            },
            readClipboard: { try await client.readClipboard(deviceID: $0) },
            writeClipboard: { deviceID, text in
                try await client.writeClipboard(deviceID: deviceID, text: text)
            },
            configureNetworkProxy: { deviceID, configuration in
                try await client.configureNetworkProxy(
                    deviceID: deviceID,
                    configuration: configuration
                )
            },
            clearNetworkProxy: { try await client.clearNetworkProxy(deviceID: $0) },
            probeNetworkProxy: { deviceID, trafficID, applicationID in
                try await client.probeNetworkProxy(
                    deviceID: deviceID,
                    trafficID: trafficID,
                    applicationID: applicationID
                )
            },
            openNetworkEvents: { deviceID, trafficID in
                let stream = try await client.openNetworkEvents(
                    deviceID: deviceID,
                    trafficID: trafficID
                )
                return TrailCommandNetworkEventStream(
                    opened: stream.opened,
                    consumeEvents: { handler in
                        for try await event in stream.events {
                            try handler(event)
                        }
                    },
                    close: { try await stream.close() }
                )
            },
            startNetworkTraffic: { deviceID, applicationID, trafficID, relaunch in
                try await client.startNetworkTraffic(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    trafficID: trafficID,
                    relaunch: relaunch
                )
            },
            networkTrafficState: { try await client.networkTrafficState(deviceID: $0) },
            reactNativeStatus: { try await client.reactNativeStatus(deviceID: $0, applicationID: $1) },
            reconnectReactNative: { try await client.reconnectReactNative(deviceID: $0, applicationID: $1) },
            stopNetworkTraffic: { try await client.stopNetworkTraffic(deviceID: $0) },
            microphone: { try await client.microphone(deviceID: $0) },
            setMicrophone: { try await client.setMicrophone($1, deviceID: $0) },
            soundOutput: { try await client.soundOutput(deviceID: $0) },
            changeSoundOutput: { try await client.changeSoundOutput($1, deviceID: $0) },
            microphoneDriver: { try await client.microphoneDriver() },
            changeMicrophoneDriver: { try await client.changeMicrophoneDriver($0, restartSimulators: $1) },
            describeCamera: { try await client.describeCamera(deviceID: $0) },
            setCameraSource: { deviceID, selection in
                try await client.setCameraSource(deviceID: deviceID, selection: selection)
            },
            confirmCameraActive: { try await client.confirmCameraActive(deviceID: $0) },
            clearCamera: { try await client.clearCamera(deviceID: $0) },
            cameraRuntimeHealth: { try await client.cameraRuntimeHealth(deviceID: $0) },
            hostCameras: { try await client.hostCameras(deviceID: $0) },
            restartCameraRuntime: { try await client.restartCameraRuntime(deviceID: $0) },
            releaseCameraRuntime: { try await client.releaseCameraRuntime(deviceID: $0) },
            captureCameraPreview: { deviceID, maxWidth, format in
                try await client.captureCameraPreview(
                    deviceID: deviceID,
                    maxWidth: maxWidth,
                    format: format
                )
            },
            readCameraCodes: { try await client.readCameraCodes(deviceID: $0) },
            openSessionHold: { deviceID in
                let hold = try await client.openSessionHold(deviceID: deviceID)
                return TrailCommandSessionHold(
                    acquiredSession: hold.acquiredSession,
                    events: hold.events,
                    release: { try await hold.release() }
                )
            },
            openScreenStream: { deviceID in
                let stream = try await client.openScreenStream(deviceID: deviceID)
                return TrailCommandScreenStream(
                    opened: stream.opened,
                    consumeEvents: { handler in
                        for try await event in stream.events {
                            try handler(event)
                        }
                    },
                    close: { try await stream.close() }
                )
            },
            screenInfo: { try await client.screenInfo(deviceID: $0) },
            protectedScreen: { try await client.protectedScreenResult(deviceID: $0) },
            captureScreenImage: { try await client.captureScreenImage(deviceID: $0) },
            capturePerceptionSnapshot: { deviceID, applicationID in
                try await client.capturePerceptionSnapshot(
                    deviceID: deviceID,
                    applicationID: applicationID
                )
            },
            captureAgentPerceptionSnapshot: { deviceID, applicationID, include in
                try await client.captureAgentPerceptionSnapshot(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    include: include
                )
            },
            performInput: { deviceID, action, completion, scrollIntoView, expectScreenReader in
                try await client.performAgentInput(
                    deviceID: deviceID,
                    action: action,
                    completion: completion,
                    scrollIntoView: scrollIntoView,
                    expectScreenReader: expectScreenReader
                )
            },
            scroll: { deviceID, request in
                try await client.scrollAgent(deviceID: deviceID, request: request)
            },
            waitForSynchronization: { deviceID, applicationID, policy, baseline in
                try await client.waitForAgentSynchronization(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    policy: policy,
                    baseline: baseline
                )
            },
            waitForElement: { deviceID, applicationID, condition, timeout, poll in
                try await client.waitForAgentElement(
                    deviceID: deviceID,
                    applicationID: applicationID,
                    condition: condition,
                    timeoutMilliseconds: timeout,
                    pollIntervalMilliseconds: poll
                )
            },
            scenario: .live(client),
            batch: .live(client),
            currentDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
            writeFile: { data, destination, overwrite in
                try TrailScreenshotFile.write(
                    data,
                    to: destination,
                    overwrite: overwrite
                )
            },
            waitForInterrupt: { await TrailInterruptSignal.shared.wait() },
            waitForDuration: { duration in try await Task.sleep(for: duration) },
            writeStandardOutput: { TrailStandardStream.stdout.write($0) },
            writeStandardError: { TrailStandardStream.stderr.write($0) },
            standardErrorIsTTY: TrailTerminal.standardErrorIsTTY,
            takeDaemonNotice: { client.takeDaemonNotice() }
        )
    }
}

enum TrailCommandContext {
    @TaskLocal static var environment = TrailCommandEnvironment.live()
}

private enum TrailStandardStream {
    case stdout
    case stderr

    func write(_ value: String) {
        let handle: FileHandle
        switch self {
        case .stdout:
            handle = .standardOutput
        case .stderr:
            handle = .standardError
        }
        handle.write(Data(value.utf8))
    }
}
