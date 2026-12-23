import Foundation
import TrailClient
import TrailInstallation

protocol TrailMCPScreenStreamHandle: Sendable {
    var opened: ScreenStreamOpened { get }

    func close() async throws
}

extension ScreenStream: TrailMCPScreenStreamHandle {}

protocol TrailMCPClient: Sendable {
    var deviceSessionID: String? { get }
    /// The daemon coexistence notice this client observed, handed out once
    /// (`TrailClient.takeDaemonNotice`). Clients without a daemon have none.
    func takeDaemonNotice() -> DaemonCoexistence.Notice?
    func daemonHealth() async throws -> DaemonHealth?
    func hostReadiness() async throws -> HostReadinessReport
    func exportDiagnostics(to destination: URL?, note: String?) async throws -> DiagnosticsExport
    /// What quitting does, the same document as Trail Desktop's Settings.
    func quitSettings() async throws -> TrailQuitSettings
    func changeQuitSettings(
        keepInMenuBar: Bool?,
        devicesOnQuit: TrailQuitDevicesPolicy?
    ) async throws -> TrailQuitSettings
    /// What Captures do (the device's sound), the same document as Trail Desktop's Settings.
    func captureSettings() async throws -> TrailCaptureSettings
    func changeCaptureSettings(
        recordsDeviceSound: Bool?,
        soundReminderSuppressed: Bool?
    ) async throws -> TrailCaptureSettings
    /// What each platform needs before it has a device, and every setup job.
    func platformSetup() async throws -> TrailPlatformSetupSnapshot
    func startPlatformSetup(
        platform: DevicePlatform,
        confirm: Bool,
        build: String?,
        model: String?,
        acceptedLicenses: [String],
        systemVersion: String?,
        deviceName: String?,
        components: [String]
    ) async throws -> TrailPlatformSetupJob
    func platformSetupLicense(platform: DevicePlatform, id: String) async throws -> TrailPlatformSetupLicenseText
    func cancelPlatformSetup(platform: DevicePlatform) async throws -> TrailPlatformSetupJob?
    func detectPlatformSetup() async throws -> TrailPlatformSetupSnapshot

    /// The enabled toolsets, the same document as Trail Desktop's Settings and `trail integrations toolsets`.
    func toolsets() async throws -> TrailToolsetSettings
    /// Replaces the enabled toolsets (`basic` is always kept) and returns the settings after it.
    func setToolsets(_ enabled: Set<TrailToolset>) async throws -> TrailToolsetSettings
    func devices() async throws -> DeviceList
    func startDevice(deviceID: String, coldBoot: Bool) async throws -> DeviceStartReceipt
    func stopDevice(deviceID: String) async throws -> DeviceStopReceipt
    func restartDevice(deviceID: String) async throws -> DeviceRestartReceipt
    /// The device's 3D model descriptor; MCP never carries the model bytes.
    func resolveDeviceModel(deviceID: String) async throws -> DeviceModelDescriptor
    func sessions() async throws -> SessionList
    /// The daemon's observation channel, one stream per state topic. The client
    /// reconnects by itself; the stream yields `.stale` meanwhile and ends only on cancellation.
    func observeDevices() -> AsyncThrowingStream<TrailObserved<DeviceList>, any Error>
    func observeSessions() -> AsyncThrowingStream<TrailObserved<[SessionSnapshot]>, any Error>
    /// The enabled toolsets (`toolsets` topic): the snapshot on subscribe and every change.
    func observeToolsets() -> AsyncThrowingStream<TrailObserved<TrailToolsetSettings>, any Error>
    func observeApplicationContext(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<ApplicationContextSnapshot>, any Error>
    /// One app's permissions as the daemon follows them (`permissions` topic): a reading, or why
    /// there is none right now.
    func observeAppPermissions(
        deviceID: String,
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppPermissionsResult>>, any Error>
    /// The device's Camera state as the Camera controller pushes it (`camera` topic): a reading
    /// in the Camera health shape, or why there is none right now.
    func observeCamera(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<CameraRuntimeHealthResult>>, any Error>
    func observeMicrophone(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<MicrophoneState>, any Error>
    /// The device's Location trip as the trip player pushes it (`locationTrip`).
    func observeLocationTrip(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<LocationTripStatus>, any Error>
    /// The road of the device's trip, pushed once per trip (`locationTripPath`).
    func observeLocationTripPath(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<LocationTripPath>, any Error>
    /// Who uses the device (`deviceDrivers`).
    func observeDeviceDrivers(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<DeviceDrivers>, any Error>
    /// The device's screen reader state (`screenReader` topic): a reading, or why there is none.
    func observeScreenReader(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderStateResult>>, any Error>
    /// The element under the screen reader's cursor (`screenReaderCursor` topic): a reading in the
    /// `read: cursor` shape, unavailable while the reader is off.
    func observeScreenReaderCursor(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderReadResult>>, any Error>
    /// The network condition of the device's current traffic (`networkCondition` topic).
    func observeNetworkCondition(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkConditionState>>, any Error>
    /// The Mac cameras the device's Camera can use (`hostCameras` topic).
    func observeHostCameras(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<HostCameraCatalogResult>>, any Error>
    /// The device's screen geometry (`screenGeometry` topic).
    func observeScreenGeometry(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenInfo>>, any Error>
    /// The device's simulated location (`location` topic).
    func observeLocation(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<LocationReadbackResult>>, any Error>
    /// The saved places (`locationPlaces` topic).
    func observeLocationPlaces() -> AsyncThrowingStream<TrailObserved<LocationPlacesSnapshot>, any Error>
    func observeMicrophonePresets(
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<MicrophonePresetCollection>, any Error>

    /// Where one device plays on the Mac (`soundOutput` topic).
    func observeSoundOutput(deviceID: String) -> AsyncThrowingStream<TrailObserved<SoundOutputState>, any Error>
    /// One application's saved Deep Links (`deepLinks` topic).
    func observeDeepLinks(
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<SavedDeepLinkCollection>, any Error>
    /// One app's App Data sources (`appDataSources` topic).
    func observeAppDataSources(
        deviceID: String,
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataSourceList>>, any Error>
    /// One App Data source's content (`appDataContent` topic).
    func observeAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataContentResult>>, any Error>
    /// The first page of one App Data table (`appDataTable` topic).
    func observeAppDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataTableResult>>, any Error>
    /// One app's perception snapshot (`perception` topic).
    func observePerception(
        deviceID: String,
        applicationID: String,
        intervalMilliseconds: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerceptionSnapshot>>, any Error>
    /// The device's accessibility tree (`accessibilityTree` topic).
    func observeAccessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail,
        applicationID: String?,
        include: Set<AccessibilityTreeLayer>,
        intervalMilliseconds: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilityTreeResult>>, any Error>
    /// What stands between the user and the app (`screenGate` topic).
    func observeScreenGate(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<ScreenGate>, any Error>
    /// The device's fold (`fold` topic).
    func observeFold(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceFoldResult>>, any Error>
    /// The device's performance sample (`performance` topic).
    func observePerformance(
        deviceID: String,
        applicationID: String?,
        processID: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerformanceSample>>, any Error>
    /// The Simulator's system services (`simulatorServices` topic).
    func observeSimulatorServices(
        deviceID: String,
        bundleID: String?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<TrailSimulatorProfile>>, any Error>
    /// The device's accessibility settings (`accessibilitySettings` topic).
    func observeAccessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilitySettingsResult>>, any Error>
    /// One app's React Native inspection status (`reactNative` topic).
    func observeReactNative(
        deviceID: String,
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ReactNativeStatus>>, any Error>
    /// The device's Network capture state (`networkTraffic` topic).
    func observeNetworkTraffic(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkTrafficState>>, any Error>
    /// The device's biometric enrollment (`biometricEnrollment` topic).
    func observeBiometricEnrollment(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<BiometricEnrollmentResult>>, any Error>
    /// The device's installed applications (`applications` topic).
    func observeApplications(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ApplicationList>>, any Error>
    /// The device's language, region, time zone and time (`regional` topic).
    func observeRegional(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<RegionalSettingsResult>>, any Error>
    /// The device's auto-rotate setting (`rotationLock` topic).
    func observeRotationLock(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceRotationLockResult>>, any Error>
    /// The Capture gallery, newest first (`captures` topic).
    func observeCaptures() -> AsyncThrowingStream<TrailObserved<CaptureListResult>, any Error>
    /// Where the terminal `trail` command link points (`commandLink` topic).
    func observeCommandLink() -> AsyncThrowingStream<TrailObserved<CommandLinkState>, any Error>
    /// The terminal `trail` command link and this process's `PATH` facts (local, like `trail cli status`).
    func commandLinkReport() throws -> TrailCommandLinkReport
    /// Installs, replaces or removes the terminal command link (local, like `trail cli install|remove`).
    func changeCommandLink(_ action: TrailCommandLinkAction) throws -> TrailCommandLinkReport
    func probeSession(deviceID: String) async throws -> SessionProbeResult
    func screenInfo(deviceID: String) async throws -> ScreenInfo
    func captureScreenImage(deviceID: String) async throws -> ScreenCapture
    func protectedScreenResult(deviceID: String) async throws -> ProtectedScreenResult
    func forgetDevice(deviceID: String) async throws -> DeviceForgetReceipt
    func deleteDevice(deviceID: String) async throws -> DeviceDeleteReceipt
    func useDevice(deviceID: String) async throws -> DeviceUseReceipt
    func releaseDevice(deviceID: String) async throws -> DeviceUseReleaseReceipt
    func takeOverDevice(deviceID: String) async throws -> DeviceTakeOverReceipt
    func deviceControl(deviceID: String) async throws -> DeviceControlState
    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt
    func physicalDevicePreferences() async throws -> PhysicalDevicePreferences
    func setPhysicalDevicePreferences(_ preferences: PhysicalDevicePreferences) async throws -> PhysicalDevicePreferences
    func capturePerceptionSnapshot(
        deviceID: String,
        applicationID: String?
    ) async throws -> PerceptionSnapshot
    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?
    ) async throws -> PerceptionSnapshot
    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        include: Set<PerceptionLayer>
    ) async throws -> PerceptionSnapshot
    func performInput(
        deviceID: String,
        action: InputAction,
        actionID: String?,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool,
        expectScreenReader: ScreenReaderExpectation?
    ) async throws -> ActionReceipt
    func performAgentInput(
        deviceID: String,
        action: InputAction,
        actionID: String?,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool,
        expectScreenReader: ScreenReaderExpectation?
    ) async throws -> ActionReceipt
    /// Scroll until an element qualifies, or one page (J3), with the agent's
    /// compact snapshot projection.
    func screenReaderState(deviceID: String, enabled: Bool?) async throws -> ScreenReaderStateResult
    func setScreenReaderSpeechRate(deviceID: String, value: Double) async throws -> ScreenReaderStateResult
    func setScreenReaderCaptionPanel(deviceID: String, shown: Bool) async throws -> ScreenReaderStateResult
    func regionalSettings(deviceID: String) async throws -> RegionalSettingsResult
    func applyRegionalChanges(
        deviceID: String,
        changes: RegionalChanges,
        relaunchArguments: [String]
    ) async throws -> RegionalChangeResult
    func previewRegionalChanges(deviceID: String, changes: RegionalChanges) async throws -> RegionalChangeResult
    func performScreenReaderCommand(deviceID: String, command: ScreenReaderCommand) async throws -> ScreenReaderCommandResult
    func moveScreenReaderCursor(deviceID: String, to target: ScreenReaderCursorTarget) async throws -> ScreenReaderCommandResult
    func readScreenReader(deviceID: String, _ read: ScreenReaderReadKind, since: UInt64?) async throws -> ScreenReaderReadResult
    func scrollAgent(
        deviceID: String,
        request: ScrollRequest
    ) async throws -> ScrollResult
    func waitForSynchronization(
        deviceID: String,
        applicationID: String?,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?
    ) async throws -> SynchronizationWaitResult
    func waitForAgentSynchronization(
        deviceID: String,
        applicationID: String?,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?
    ) async throws -> SynchronizationWaitResult
    /// Element wait (D7) with the agent's compact snapshot.
    func waitForAgentElement(
        deviceID: String,
        applicationID: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds: UInt64,
        pollIntervalMilliseconds: UInt64
    ) async throws -> SynchronizationWaitResult
    func openScreenStreamProbe(deviceID: String) async throws -> any TrailMCPScreenStreamHandle
    // Action batches and assertions.
    func runActionBatch(
        deviceID: String,
        steps: [TrailActionBatchStep],
        secrets: [String: String],
        batchID: String,
        agentEvidence: Bool
    ) async throws -> TrailActionBatchResult
    func readActionBatch(batchID: String) async throws -> TrailActionBatchDetail
    func assertElement(
        deviceID: String,
        applicationID: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds: UInt64,
        pollIntervalMilliseconds: UInt64?,
        agentEvidence: Bool
    ) async throws -> TrailElementAssertion

    func toolCapabilities(deviceID: String) async throws -> ToolCapabilityReport
    func readLogBackfill(
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        limit: Int,
        lookbackSeconds: Int,
        source: LogSource?
    ) async throws -> LogBackfillResult
    func exportLogArchive(
        deviceID: String,
        lookbackSeconds: Int?,
        destinationDirectory: String
    ) async throws -> LogArchiveExport
    func samplePerformance(
        deviceID: String,
        applicationID: String?,
        processID: Int?
    ) async throws -> PerformanceSample
    func listAppDataSources(
        deviceID: String,
        applicationID: String
    ) async throws -> AppDataSourceList
    func readAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String
    ) async throws -> AppDataContentResult
    func readAppDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool
    ) async throws -> AppDataTableResult
    func captureAccessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail,
        applicationID: String?,
        include: Set<AccessibilityTreeLayer>
    ) async throws -> AccessibilityTreeResult
    func accessibilityHitTest(
        deviceID: String,
        point: NormalizedPoint
    ) async throws -> AccessibilityHitTestResult
    func accessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode
    ) async throws -> AccessibilitySettingsResult
    func applyAccessibilitySetting(
        deviceID: String,
        key: AccessibilitySettingKey,
        value: String
    ) async throws -> AccessibilitySettingMutationResult
    func restoreAccessibilitySettings(
        deviceID: String,
        settings: [AccessibilitySettingState]
    ) async throws -> AccessibilitySettingsResult
    func restartAccessibilityService(deviceID: String) async throws -> AccessibilityServiceRestartResult
    func setLocation(
        deviceID: String,
        latitude: Double,
        longitude: Double,
        place: LocationPlace?
    ) async throws -> LocationMutationResult
    func clearLocation(deviceID: String) async throws -> LocationMutationResult
    func currentLocation(deviceID: String) async throws -> LocationReadbackResult
    func locationPlaces() async throws -> LocationPlacesSnapshot
    func saveLocationPlace(
        id: UUID?,
        name: String,
        detail: String?,
        coordinates: LocationCoordinates,
        placeID: String?,
        pinned: Bool?
    ) async throws -> LocationPlacesSnapshot
    func setLocationPlacePinned(id: UUID, pinned: Bool) async throws -> LocationPlacesSnapshot
    func searchLocationPlaces(
        query: String,
        deviceID: String?,
        limit: Int?
    ) async throws -> LocationSearchResult
    func deleteLocationPlace(id: UUID) async throws -> LocationPlacesSnapshot
    func startLocationTrip(
        deviceID: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode
    ) async throws -> LocationTripStatus
    func locationTrip(deviceID: String) async throws -> LocationTripStatus
    func controlLocationTrip(
        deviceID: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode?
    ) async throws -> LocationTripStatus
    func deviceFold(deviceID: String) async throws -> DeviceFoldResult
    func changeDeviceFold(
        deviceID: String,
        target: DeviceFoldTarget,
        orientation: DevicePhysicalOrientation?,
        sweepMilliseconds: Int?
    ) async throws -> DeviceFoldChangeResult
    func changeDeviceOrientation(
        deviceID: String,
        orientation: DevicePhysicalOrientation
    ) async throws -> DeviceOrientationChangeResult
    /// A physical Android device's own auto-rotate setting.
    func deviceRotationLock(deviceID: String) async throws -> DeviceRotationLockResult
    func setDeviceRotationLock(deviceID: String, automatic: Bool) async throws -> DeviceRotationLockResult
    /// Wi-Fi pairing and connection of physical devices. The pairing code and the
    /// QR payload are secrets: never log or store them.
    func startPhysicalDevicePairing(
        platform: DevicePlatform,
        method: PhysicalDevicePairingMethod,
        code: String?,
        address: String?
    ) async throws -> PhysicalDevicePairingTicket
    func physicalDevicePairing(id: String) async throws -> PhysicalDevicePairingTicket
    func cancelPhysicalDevicePairing(id: String) async throws -> PhysicalDevicePairing
    func connectPhysicalDevice(platform: DevicePlatform, address: String) async throws -> PhysicalDeviceConnectionResult
    func disconnectPhysicalDevice(platform: DevicePlatform, address: String) async throws -> PhysicalDeviceConnectionResult
    func disconnectDeviceWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult
    func useDeviceOverWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult
    func restartADBServer() async throws
    func observeDevicePairings() -> AsyncThrowingStream<TrailObserved<PhysicalDevicePairingList>, any Error>
    func presentDevice(deviceID: String) async throws -> DevicePresentationResult
    func diagnoseDeviceFrame(deviceID: String) async throws -> DeviceShellFrameDiagnosisReport
    func repairDeviceFrame(deviceID: String, confirm: Bool) async throws -> DeviceShellFrameRepairReport
    func startCapture(
        deviceID: String,
        kind: CaptureKind,
        applicationID: String?,
        deviceSound: Bool?
    ) async throws -> CaptureResult
    func stopCapture(captureID: String) async throws -> CaptureResult
    func listCaptures(deviceID: String?, kind: CaptureKind?) async throws -> CaptureListResult
    func exportCapture(_ reference: CaptureReference, options: CaptureExportOptions) async throws -> CaptureExportResult
    func readCapture(_ reference: CaptureReference) async throws -> CaptureResult
    func importCapture(path: String) async throws -> CaptureImportResult
    func deleteCaptures(captureIDs: [String]) async throws -> CaptureDeleteResult
    func listCrashes(_ query: CrashListQuery) async throws -> CrashListResult
    func readCrash(_ reference: String, detail: CrashDetail, wait: Duration?) async throws -> CrashReadResult
    func simulatorProfileCatalog() async throws -> TrailSimulatorProfileCatalog
    func performRemoteAccess(_ action: TrailRemoteAccessAction) async throws -> TrailRemoteAccessStatus
    func networkSharing() async throws -> TrailNetworkSharingStatus
    func changeNetworkSharing(_ change: TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus
    func startNetworkSharingInvitation() async throws -> TrailNetworkSharingInvitation
    func markingPendingRequestsShown(_ status: TrailRemoteAccessStatus) async -> TrailRemoteAccessStatus
    func simulatorProfile(deviceID: String?, bundleID: String?) async throws -> TrailSimulatorProfile
    func changeSimulatorProfile(
        _ change: TrailSimulatorProfileChange,
        deviceID: String?
    ) async throws -> TrailSimulatorProfile
    func measureSimulatorProfile(
        deviceID: String,
        topCount: Int
    ) async throws -> TrailSimulatorMeasurement
    func listAppPermissions(
        deviceID: String,
        bundleID: String
    ) async throws -> AppPermissionsResult
    func setAppPermission(
        deviceID: String,
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus
    ) async throws -> AppPermissionsResult
    func resetAppPermissions(
        deviceID: String,
        bundleID: String
    ) async throws -> AppPermissionsResult
    func detectBiometricPrompt(deviceID: String) async throws -> BiometricPromptResult
    func biometricEnrollment(deviceID: String) async throws -> BiometricEnrollmentResult
    func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool
    ) async throws -> BiometricEnrollmentResult
    func respondToBiometricPrompt(
        deviceID: String,
        outcome: BiometricMatchOutcome
    ) async throws -> BiometricMatchResult
    func readClipboard(deviceID: String) async throws -> ClipboardReadResult
    // Scenario.
    func validateScenario(source: String, fileName: String) async throws -> TrailScenarioValidation
    func startScenarioRun(
        deviceID: String,
        source: String,
        fileName: String,
        environment: [String: String]
    ) async throws -> TrailScenarioRunStart
    func readScenarioRun(_ selector: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult
    func cancelScenarioRun(_ selector: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult
    func scenarioSchema() async throws -> Data
    func followScenarioRun(
        deviceID: String,
        runID: String,
        deadline: ContinuousClock.Instant?,
        progress: @escaping @Sendable (TrailScenarioRunResult) async -> Void
    ) async throws -> TrailScenarioRunResult
    func writeClipboard(
        deviceID: String,
        text: String
    ) async throws -> ClipboardWriteResult
    func configureNetworkProxy(
        deviceID: String,
        configuration: NetworkProxyConfiguration
    ) async throws -> NetworkProxyConfigurationResult
    func clearNetworkProxy(deviceID: String) async throws -> NetworkProxyClearResult
    func probeNetworkProxy(
        deviceID: String,
        trafficID: String,
        applicationID: String
    ) async throws -> NetworkProxyProbeResult
    /// With `relaunch`, relaunches the app when the traffic needs it to attach and returns the
    /// intercepting traffic (the same operation as the CLI's `--relaunch`).
    func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String?,
        relaunch: Bool
    ) async throws -> NetworkTrafficState
    func networkTrafficState(deviceID: String) async throws -> NetworkTrafficState
    func reactNativeStatus(deviceID: String, applicationID: String) async throws -> ReactNativeStatus
    func reconnectReactNative(deviceID: String, applicationID: String) async throws -> ReactNativeStatus
    func stopNetworkTraffic(deviceID: String) async throws -> NetworkTrafficState
    func readNetworkFlowBody(
        trafficID: String,
        flowID: String,
        direction: NetworkBodyDirection
    ) async throws -> NetworkBodyReadResult
    func exportNetworkHAR(trafficID: String) async throws -> NetworkHARExportResult
    func networkConditionState(trafficID: String) async throws -> NetworkConditionState
    func applyNetworkCondition(
        trafficID: String,
        condition: NetworkCondition
    ) async throws -> NetworkConditionState
    func clearNetworkCondition(trafficID: String) async throws -> NetworkConditionState
    func reconcileNetworkCondition(trafficID: String) async throws -> NetworkConditionState
    func queryNetworkFlows(
        deviceID: String?,
        trafficID: String,
        operation: NetworkFlowQueryOperation,
        flowID: String?,
        limit: Int,
        filter: NetworkFlowQueryFilter
    ) async throws -> NetworkFlowQueryResult
    func microphone(deviceID: String) async throws -> MicrophoneState
    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws -> MicrophoneState
    func describeCamera(deviceID: String) async throws -> CameraDescriptionResult
    func setCameraSource(
        deviceID: String,
        selection: CameraSourceSelection
    ) async throws -> CameraMutationResult
    func clearCamera(deviceID: String) async throws -> CameraMutationResult
    func cameraRuntimeHealth(deviceID: String) async throws -> CameraRuntimeHealthResult
    func restartCameraRuntime(deviceID: String) async throws -> CameraMutationResult
    func releaseCameraRuntime(deviceID: String) async throws -> CameraMutationResult
    func confirmCameraActive(deviceID: String) async throws -> CameraActivationConfirmationResult
    func captureCameraPreview(
        deviceID: String,
        maxWidth: Int?,
        format: CameraPreviewFormat
    ) async throws -> CameraPreviewResult
    func readCameraCodes(deviceID: String) async throws -> CameraCodesResult
    func hostCameras(deviceID: String) async throws -> HostCameraCatalogResult
    func listApplications(deviceID: String) async throws -> ApplicationList
    func applicationContext(deviceID: String) async throws -> ApplicationContextSnapshot
    func selectApplication(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationOperationReceipt
    func installApplication(
        deviceID: String,
        bundleURL: URL
    ) async throws -> ApplicationOperationReceipt
    func uninstallApplication(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationOperationReceipt
    func launchApplication(
        deviceID: String,
        applicationID: String?,
        options: ApplicationLaunchOptions
    ) async throws -> ApplicationOperationReceipt
    func activateApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt
    func terminateApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt
    func resetApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt
    func clearApplicationData(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt
    func applicationDetails(
        deviceID: String,
        applicationID: String?,
        includeDataSize: Bool
    ) async throws -> ApplicationDetails
    func exportApplication(
        deviceID: String,
        applicationID: String?,
        destination: URL
    ) async throws -> ApplicationExport
    func openURL(deviceID: String, url: URL) async throws -> ApplicationOperationReceipt
    func applicationIconImage(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationIconResult
    func soundOutput(deviceID: String) async throws -> SoundOutputState
    func changeSoundOutput(_ change: SoundOutputChange, deviceID: String) async throws -> SoundOutputState
    func microphonePresets(applicationID: String) async throws -> MicrophonePresetCollection
    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws -> MicrophonePresetCollection
    func deleteMicrophonePreset(id: String, applicationID: String) async throws -> MicrophonePresetCollection
    func savedDeepLinks(applicationID: String) async throws -> SavedDeepLinkCollection
    func saveDeepLink(
        applicationID: String,
        name: String,
        url: URL
    ) async throws -> SavedDeepLinkCollection
    func deleteSavedDeepLink(
        applicationID: String,
        linkID: String
    ) async throws -> SavedDeepLinkDeletion
}

extension TrailMCPClient {
    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?
    ) async throws -> PerceptionSnapshot {
        try await capturePerceptionSnapshot(deviceID: deviceID, applicationID: applicationID)
    }

    /// A client without layers (a test double) reads the lean projection.
    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        include _: Set<PerceptionLayer>
    ) async throws -> PerceptionSnapshot {
        try await captureAgentPerceptionSnapshot(deviceID: deviceID, applicationID: applicationID)
    }

    func performAgentInput(
        deviceID: String,
        action: InputAction,
        actionID: String?,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool,
        expectScreenReader: ScreenReaderExpectation?
    ) async throws -> ActionReceipt {
        try await performInput(
            deviceID: deviceID,
            action: action,
            actionID: actionID,
            completion: completion,
            scrollIntoView: scrollIntoView,
            expectScreenReader: expectScreenReader
        )
    }

    /// Test doubles that never exercise regional settings need not implement them; `TrailClient` does.
    func regionalSettings(deviceID _: String) async throws -> RegionalSettingsResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Language, region and time are unavailable.")
    }

    func applyRegionalChanges(
        deviceID _: String,
        changes _: RegionalChanges,
        relaunchArguments _: [String]
    ) async throws -> RegionalChangeResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Language, region and time are unavailable.")
    }

    func previewRegionalChanges(deviceID _: String, changes _: RegionalChanges) async throws -> RegionalChangeResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Language, region and time are unavailable.")
    }

    /// Test doubles that never exercise the screen reader need not implement it; `TrailClient` does.
    func screenReaderState(deviceID _: String, enabled _: Bool?) async throws -> ScreenReaderStateResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "The screen reader is unavailable.")
    }

    func setScreenReaderSpeechRate(deviceID _: String, value _: Double) async throws -> ScreenReaderStateResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "The screen reader is unavailable.")
    }

    func setScreenReaderCaptionPanel(deviceID _: String, shown _: Bool) async throws -> ScreenReaderStateResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "The screen reader is unavailable.")
    }

    func performScreenReaderCommand(
        deviceID _: String,
        command _: ScreenReaderCommand
    ) async throws -> ScreenReaderCommandResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "The screen reader is unavailable.")
    }

    func moveScreenReaderCursor(
        deviceID _: String,
        to _: ScreenReaderCursorTarget
    ) async throws -> ScreenReaderCommandResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "The screen reader is unavailable.")
    }

    func readScreenReader(
        deviceID _: String,
        _: ScreenReaderReadKind,
        since _: UInt64?
    ) async throws -> ScreenReaderReadResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "The screen reader is unavailable.")
    }

    /// Test doubles that never exercise `scroll` need not implement it; `TrailClient` does.
    func scrollAgent(
        deviceID _: String,
        request _: ScrollRequest
    ) async throws -> ScrollResult {
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "This MCP client does not scroll."
        )
    }

    func waitForAgentSynchronization(
        deviceID: String,
        applicationID: String?,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?
    ) async throws -> SynchronizationWaitResult {
        try await waitForSynchronization(
            deviceID: deviceID,
            applicationID: applicationID,
            policy: policy,
            baseline: baseline,
            visualBaseline: visualBaseline
        )
    }

    func queryNetworkFlows(
        deviceID _: String?,
        trafficID _: String,
        operation _: NetworkFlowQueryOperation,
        flowID _: String?,
        limit _: Int,
        filter _: NetworkFlowQueryFilter
    ) async throws -> NetworkFlowQueryResult {
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Network flow queries are unavailable."
        )
    }
}

/// Test doubles that never watch the observation channel answer unavailable; `TrailClient` does not.
extension TrailMCPClient {
    func observeDevices() -> AsyncThrowingStream<TrailObserved<DeviceList>, any Error> {
        Self.unavailableObservation()
    }

    func observeSessions() -> AsyncThrowingStream<TrailObserved<[SessionSnapshot]>, any Error> {
        Self.unavailableObservation()
    }

    func observeApplicationContext(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<ApplicationContextSnapshot>, any Error> {
        Self.unavailableObservation()
    }

    func observeAppPermissions(
        deviceID _: String,
        applicationID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppPermissionsResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeCamera(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<CameraRuntimeHealthResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeMicrophone(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<MicrophoneState>, any Error> {
        Self.unavailableObservation()
    }

    func observeLocationTrip(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<LocationTripStatus>, any Error> {
        Self.unavailableObservation()
    }

    func observeLocationTripPath(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<LocationTripPath>, any Error> {
        Self.unavailableObservation()
    }

    func observeDeviceDrivers(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<DeviceDrivers>, any Error> {
        Self.unavailableObservation()
    }

    func observeScreenReader(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderStateResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeScreenReaderCursor(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderReadResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeNetworkCondition(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkConditionState>>, any Error> {
        Self.unavailableObservation()
    }

    func observeHostCameras(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<HostCameraCatalogResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeScreenGeometry(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenInfo>>, any Error> {
        Self.unavailableObservation()
    }

    func observeLocation(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<LocationReadbackResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeLocationPlaces() -> AsyncThrowingStream<TrailObserved<LocationPlacesSnapshot>, any Error> {
        Self.unavailableObservation()
    }

    func observeSoundOutput(deviceID _: String) -> AsyncThrowingStream<TrailObserved<SoundOutputState>, any Error> {
        Self.unavailableObservation()
    }

    func observeMicrophonePresets(
        applicationID _: String
    ) -> AsyncThrowingStream<TrailObserved<MicrophonePresetCollection>, any Error> {
        Self.unavailableObservation()
    }

    func observeDeepLinks(
        applicationID _: String
    ) -> AsyncThrowingStream<TrailObserved<SavedDeepLinkCollection>, any Error> {
        Self.unavailableObservation()
    }

    func observeAppDataSources(
        deviceID _: String,
        applicationID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataSourceList>>, any Error> {
        Self.unavailableObservation()
    }

    func observeAppDataContent(
        deviceID _: String,
        applicationID _: String,
        sourceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataContentResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeAppDataTable(
        deviceID _: String,
        applicationID _: String,
        sourceID _: String,
        table _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataTableResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observePerception(
        deviceID _: String,
        applicationID _: String,
        intervalMilliseconds _: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerceptionSnapshot>>, any Error> {
        Self.unavailableObservation()
    }

    func observeAccessibilityTree(
        deviceID _: String,
        detail _: AccessibilityTreeDetail,
        applicationID _: String?,
        include _: Set<AccessibilityTreeLayer>,
        intervalMilliseconds _: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilityTreeResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeScreenGate(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<ScreenGate>, any Error> {
        Self.unavailableObservation()
    }

    func observeFold(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceFoldResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observePerformance(
        deviceID _: String,
        applicationID _: String?,
        processID _: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerformanceSample>>, any Error> {
        Self.unavailableObservation()
    }

    func observeSimulatorServices(
        deviceID _: String,
        bundleID _: String?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<TrailSimulatorProfile>>, any Error> {
        Self.unavailableObservation()
    }

    func observeAccessibilitySettings(
        deviceID _: String,
        mode _: AccessibilitySettingsReadMode
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilitySettingsResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeReactNative(
        deviceID _: String,
        applicationID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ReactNativeStatus>>, any Error> {
        Self.unavailableObservation()
    }

    func observeNetworkTraffic(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkTrafficState>>, any Error> {
        Self.unavailableObservation()
    }

    func observeBiometricEnrollment(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<BiometricEnrollmentResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeApplications(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ApplicationList>>, any Error> {
        Self.unavailableObservation()
    }

    func observeRegional(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<RegionalSettingsResult>>, any Error> {
        Self.unavailableObservation()
    }

    func observeRotationLock(
        deviceID _: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceRotationLockResult>>, any Error> {
        Self.unavailableObservation()
    }

    /// Test doubles that never exercise the rotation lock need not implement it; `TrailClient` does.
    func deviceRotationLock(deviceID _: String) async throws -> DeviceRotationLockResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "The rotation lock is unavailable.")
    }

    func setDeviceRotationLock(deviceID _: String, automatic _: Bool) async throws -> DeviceRotationLockResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "The rotation lock is unavailable.")
    }

    func observeDevicePairings() -> AsyncThrowingStream<TrailObserved<PhysicalDevicePairingList>, any Error> {
        Self.unavailableObservation()
    }

    /// Test doubles that never pair a device over Wi-Fi need not implement it; `TrailClient` does.
    func startPhysicalDevicePairing(
        platform _: DevicePlatform,
        method _: PhysicalDevicePairingMethod,
        code _: String?,
        address _: String?
    ) async throws -> PhysicalDevicePairingTicket {
        throw TrailClientError(code: .capabilityUnavailable, message: "Wi-Fi pairing is unavailable here.")
    }

    func physicalDevicePairing(id _: String) async throws -> PhysicalDevicePairingTicket {
        throw TrailClientError(code: .capabilityUnavailable, message: "Wi-Fi pairing is unavailable here.")
    }

    func cancelPhysicalDevicePairing(id _: String) async throws -> PhysicalDevicePairing {
        throw TrailClientError(code: .capabilityUnavailable, message: "Wi-Fi pairing is unavailable here.")
    }

    func connectPhysicalDevice(
        platform _: DevicePlatform,
        address _: String
    ) async throws -> PhysicalDeviceConnectionResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Wi-Fi connection is unavailable here.")
    }

    func disconnectPhysicalDevice(
        platform _: DevicePlatform,
        address _: String
    ) async throws -> PhysicalDeviceConnectionResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Wi-Fi connection is unavailable here.")
    }

    func disconnectDeviceWifi(deviceID _: String) async throws -> PhysicalDeviceConnectionResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Wi-Fi connection is unavailable here.")
    }

    func useDeviceOverWifi(deviceID _: String) async throws -> PhysicalDeviceConnectionResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Wi-Fi connection is unavailable here.")
    }

    func restartADBServer() async throws {
        throw TrailClientError(code: .capabilityUnavailable, message: "Restarting the adb server is unavailable here.")
    }

    func observeCaptures() -> AsyncThrowingStream<TrailObserved<CaptureListResult>, any Error> {
        Self.unavailableObservation()
    }

    func observeCommandLink() -> AsyncThrowingStream<TrailObserved<CommandLinkState>, any Error> {
        Self.unavailableObservation()
    }

    func commandLinkReport() throws -> TrailCommandLinkReport {
        throw TrailClientError(code: .capabilityUnavailable, message: "This client does not manage the command link.")
    }

    func changeCommandLink(_ action: TrailCommandLinkAction) throws -> TrailCommandLinkReport {
        throw TrailClientError(code: .capabilityUnavailable, message: "This client does not manage the command link.")
    }

    private static func unavailableObservation<Value: Sendable>()
        -> AsyncThrowingStream<TrailObserved<Value>, any Error>
    {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: TrailClientError(
                code: .capabilityUnavailable,
                message: "The observation channel is unavailable here."
            ))
        }
    }
}

extension TrailMCPClient {
    func waitForAgentElement(
        deviceID _: String,
        applicationID _: String?,
        condition _: ElementWaitCondition,
        timeoutMilliseconds _: UInt64,
        pollIntervalMilliseconds _: UInt64
    ) async throws -> SynchronizationWaitResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Element waits are unavailable here.")
    }

    func reactNativeStatus(deviceID _: String, applicationID _: String) async throws -> ReactNativeStatus {
        throw TrailClientError(code: .capabilityUnavailable, message: "React Native inspection is unavailable.")
    }

    func reconnectReactNative(deviceID _: String, applicationID _: String) async throws -> ReactNativeStatus {
        throw TrailClientError(code: .capabilityUnavailable, message: "React Native inspection is unavailable.")
    }
}

/// Clients without action batches (benchmark harness) refuse them by name.
extension TrailMCPClient {
    func runActionBatch(
        deviceID _: String,
        steps _: [TrailActionBatchStep],
        secrets _: [String: String],
        batchID _: String,
        agentEvidence _: Bool
    ) async throws -> TrailActionBatchResult { throw Self.batchUnavailable() }
    func readActionBatch(batchID _: String) async throws -> TrailActionBatchDetail { throw Self.batchUnavailable() }
    func assertElement(
        deviceID _: String,
        applicationID _: String?,
        condition _: ElementWaitCondition,
        timeoutMilliseconds _: UInt64,
        pollIntervalMilliseconds _: UInt64?,
        agentEvidence _: Bool
    ) async throws -> TrailElementAssertion { throw Self.batchUnavailable() }

    private static func batchUnavailable() -> TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "This client does not run action batches.")
    }
}

/// Clients without Scenarios (benchmark harness, older fakes) refuse them by name.
extension TrailMCPClient {
    func validateScenario(source _: String, fileName _: String) async throws -> TrailScenarioValidation {
        throw Self.scenarioUnavailable()
    }
    func startScenarioRun(
        deviceID _: String,
        source _: String,
        fileName _: String,
        environment _: [String: String]
    ) async throws -> TrailScenarioRunStart { throw Self.scenarioUnavailable() }
    func readScenarioRun(_: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult { throw Self.scenarioUnavailable() }
    func cancelScenarioRun(_: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult { throw Self.scenarioUnavailable() }
    func scenarioSchema() async throws -> Data { throw Self.scenarioUnavailable() }
    func followScenarioRun(
        deviceID _: String,
        runID _: String,
        deadline _: ContinuousClock.Instant?,
        progress _: @escaping @Sendable (TrailScenarioRunResult) async -> Void
    ) async throws -> TrailScenarioRunResult { throw Self.scenarioUnavailable() }

    private static func scenarioUnavailable() -> TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "This client does not run Scenarios.")
    }
}

extension TrailMCPClient {
    func takeDaemonNotice() -> DaemonCoexistence.Notice? { nil }
}

extension TrailClient: TrailMCPClient {
    var deviceSessionID: String? { clientInstanceID }
    func observeToolsets() -> AsyncThrowingStream<TrailObserved<TrailToolsetSettings>, any Error> {
        observe(TrailObservationTopic<TrailToolsetSettings>.toolsets)
    }

    func observeDevices() -> AsyncThrowingStream<TrailObserved<DeviceList>, any Error> {
        observe(TrailObservationTopic<DeviceList>.devices)
    }

    func observeSessions() -> AsyncThrowingStream<TrailObserved<[SessionSnapshot]>, any Error> {
        observe(TrailObservationTopic<[SessionSnapshot]>.sessions)
    }

    func observeApplicationContext(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<ApplicationContextSnapshot>, any Error> {
        observe(TrailObservationTopic<ApplicationContextSnapshot>.applicationContext(deviceID: deviceID))
    }

    func observeAppPermissions(
        deviceID: String,
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppPermissionsResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<AppPermissionsResult>>.permissions(
            deviceID: deviceID,
            applicationID: applicationID
        ))
    }

    func observeCamera(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<CameraRuntimeHealthResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<CameraRuntimeHealthResult>>.camera(deviceID: deviceID))
    }

    func observeSoundOutput(deviceID: String) -> AsyncThrowingStream<TrailObserved<SoundOutputState>, any Error> {
        observe(TrailObservationTopic<SoundOutputState>.soundOutput(deviceID: deviceID))
    }

    func observeMicrophone(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<MicrophoneState>, any Error> {
        observe(TrailObservationTopic<MicrophoneState>.microphone(deviceID: deviceID))
    }

    func observeLocationTrip(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<LocationTripStatus>, any Error> {
        observe(TrailObservationTopic<LocationTripStatus>.locationTrip(deviceID: deviceID))
    }

    func observeLocationTripPath(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<LocationTripPath>, any Error> {
        observe(TrailObservationTopic<LocationTripPath>.locationTripPath(deviceID: deviceID))
    }

    func observeDeviceDrivers(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<DeviceDrivers>, any Error> {
        observe(TrailObservationTopic<DeviceDrivers>.deviceDrivers(deviceID: deviceID))
    }

    func observeScreenReader(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderStateResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<ScreenReaderStateResult>>.screenReader(deviceID: deviceID))
    }

    func observeScreenReaderCursor(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderReadResult>>, any Error> {
        observe(
            TrailObservationTopic<TrailObservedReading<ScreenReaderReadResult>>.screenReaderCursor(deviceID: deviceID)
        )
    }

    func observeNetworkCondition(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkConditionState>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<NetworkConditionState>>.networkCondition(deviceID: deviceID))
    }

    func observeHostCameras(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<HostCameraCatalogResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<HostCameraCatalogResult>>.hostCameras(deviceID: deviceID))
    }

    func observeScreenGeometry(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenInfo>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<ScreenInfo>>.screenGeometry(deviceID: deviceID))
    }

    func observeLocation(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<LocationReadbackResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<LocationReadbackResult>>.location(deviceID: deviceID))
    }

    func observeLocationPlaces() -> AsyncThrowingStream<TrailObserved<LocationPlacesSnapshot>, any Error> {
        observe(TrailObservationTopic<LocationPlacesSnapshot>.locationPlaces)
    }

    func observeMicrophonePresets(
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<MicrophonePresetCollection>, any Error> {
        observe(TrailObservationTopic<MicrophonePresetCollection>.microphonePresets(applicationID: applicationID))
    }

    func observeDeepLinks(
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<SavedDeepLinkCollection>, any Error> {
        observe(TrailObservationTopic<SavedDeepLinkCollection>.deepLinks(applicationID: applicationID))
    }

    func observeAppDataSources(
        deviceID: String,
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataSourceList>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<AppDataSourceList>>.appDataSources(
            deviceID: deviceID,
            applicationID: applicationID
        ))
    }

    func observeAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataContentResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<AppDataContentResult>>.appDataContent(
            deviceID: deviceID,
            applicationID: applicationID,
            sourceID: sourceID
        ))
    }

    func observeAppDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataTableResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<AppDataTableResult>>.appDataTable(
            deviceID: deviceID,
            applicationID: applicationID,
            sourceID: sourceID,
            table: table
        ))
    }

    func observePerception(
        deviceID: String,
        applicationID: String,
        intervalMilliseconds: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerceptionSnapshot>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<PerceptionSnapshot>>.perception(
            deviceID: deviceID,
            applicationID: applicationID,
            intervalMilliseconds: intervalMilliseconds
        ))
    }

    func observeAccessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail,
        applicationID: String?,
        include: Set<AccessibilityTreeLayer>,
        intervalMilliseconds: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilityTreeResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<AccessibilityTreeResult>>.accessibilityTree(
            deviceID: deviceID,
            detail: detail,
            applicationID: applicationID,
            include: include,
            intervalMilliseconds: intervalMilliseconds
        ))
    }

    func observeScreenGate(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<ScreenGate>, any Error> {
        observe(TrailObservationTopic<ScreenGate>.screenGate(deviceID: deviceID))
    }

    func observeFold(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceFoldResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<DeviceFoldResult>>.deviceFold(deviceID: deviceID))
    }

    func observePerformance(
        deviceID: String,
        applicationID: String?,
        processID: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerformanceSample>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<PerformanceSample>>.performance(
            deviceID: deviceID,
            applicationID: applicationID,
            processID: processID
        ))
    }

    func observeSimulatorServices(
        deviceID: String,
        bundleID: String?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<TrailSimulatorProfile>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<TrailSimulatorProfile>>.simulatorServices(
            deviceID: deviceID,
            bundleID: bundleID
        ))
    }

    func observeAccessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilitySettingsResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<AccessibilitySettingsResult>>.accessibilitySettings(
            deviceID: deviceID,
            mode: mode
        ))
    }

    func observeReactNative(
        deviceID: String,
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ReactNativeStatus>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<ReactNativeStatus>>.reactNative(
            deviceID: deviceID,
            applicationID: applicationID
        ))
    }

    func observeNetworkTraffic(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkTrafficState>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<NetworkTrafficState>>.networkTraffic(deviceID: deviceID))
    }

    func observeBiometricEnrollment(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<BiometricEnrollmentResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<BiometricEnrollmentResult>>.biometricEnrollment(
            deviceID: deviceID
        ))
    }

    func observeApplications(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ApplicationList>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<ApplicationList>>.applications(deviceID: deviceID))
    }

    func observeRegional(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<RegionalSettingsResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<RegionalSettingsResult>>.regional(deviceID: deviceID))
    }

    func observeRotationLock(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceRotationLockResult>>, any Error> {
        observe(TrailObservationTopic<TrailObservedReading<DeviceRotationLockResult>>.deviceRotationLock(deviceID: deviceID))
    }

    func observeDevicePairings() -> AsyncThrowingStream<TrailObserved<PhysicalDevicePairingList>, any Error> {
        observe(TrailObservationTopic<PhysicalDevicePairingList>.devicePairings)
    }

    func observeCaptures() -> AsyncThrowingStream<TrailObserved<CaptureListResult>, any Error> {
        observe(TrailObservationTopic<CaptureListResult>.captures)
    }

    func observeCommandLink() -> AsyncThrowingStream<TrailObserved<CommandLinkState>, any Error> {
        observe(TrailObservationTopic<CommandLinkState>.commandLink)
    }

    func commandLinkReport() throws -> TrailCommandLinkReport {
        TrailCommandLinkReport(link: TrailCommandLink())
    }

    func changeCommandLink(_ action: TrailCommandLinkAction) throws -> TrailCommandLinkReport {
        do {
            return try TrailCommandLink().perform(action)
        } catch let error as TrailCommandLink.Error {
            throw TrailClientError(code: .invalidArgument, message: error.description)
        }
    }

    func applicationIconImage(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationIconResult {
        try await applicationIcon(deviceID: deviceID, applicationID: applicationID)
    }

    func openScreenStreamProbe(
        deviceID: String
    ) async throws -> any TrailMCPScreenStreamHandle {
        try await openScreenStream(deviceID: deviceID)
    }
}

extension TrailMCPClient {
    var deviceSessionID: String? { nil }

    /// Historical queries can span devices. Bind an environment default, but leave
    /// the scope open when neither the caller nor the environment chose a device.
    func deviceFilter(explicitDeviceID: String?, environmentDeviceID: String?) throws -> String? {
        guard explicitDeviceID != nil || environmentDeviceID != nil else { return nil }
        return try deviceSelector(explicitDeviceID: explicitDeviceID, environmentDeviceID: environmentDeviceID)
    }

    func deviceSelector(
        explicitDeviceID: String?,
        environmentDeviceID: String?
    ) throws -> String {
        do {
            return try sessionDeviceSelector(
                explicit: explicitDeviceID,
                environment: environmentDeviceID,
                clientInstanceID: deviceSessionID,
                parameter: "deviceId"
            )
        } catch let error as TrailClientError {
            throw TrailMCPArgumentError(message: error.message)
        }
    }
}

/// Doubles without network sharing answer unavailable.
extension TrailMCPClient {
    func networkSharing() async throws -> TrailNetworkSharingStatus {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network sharing is unavailable here.")
    }

    func changeNetworkSharing(_: TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network sharing is unavailable here.")
    }

    func startNetworkSharingInvitation() async throws -> TrailNetworkSharingInvitation {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network sharing is unavailable here.")
    }
}

/// Doubles without remote access answer unavailable.
extension TrailMCPClient {
    func performRemoteAccess(_: TrailRemoteAccessAction) async throws -> TrailRemoteAccessStatus {
        throw TrailClientError(code: .capabilityUnavailable, message: "Remote access is unavailable here.")
    }

    func markingPendingRequestsShown(_ status: TrailRemoteAccessStatus) async -> TrailRemoteAccessStatus { status }
}

/// Clients without the quit settings surface (test and benchmark doubles) answer unavailable.
extension TrailMCPClient {
    func quitSettings() async throws -> TrailQuitSettings {
        throw TrailClientError(code: .capabilityUnavailable, message: "Quit settings are unavailable here.")
    }

    func changeQuitSettings(
        keepInMenuBar _: Bool?,
        devicesOnQuit _: TrailQuitDevicesPolicy?
    ) async throws -> TrailQuitSettings {
        throw TrailClientError(code: .capabilityUnavailable, message: "Quit settings are unavailable here.")
    }
}

/// Clients without the capture settings surface (test and benchmark doubles) answer unavailable.
extension TrailMCPClient {
    func captureSettings() async throws -> TrailCaptureSettings {
        throw TrailClientError(code: .capabilityUnavailable, message: "Capture settings are unavailable here.")
    }

    func changeCaptureSettings(
        recordsDeviceSound _: Bool?,
        soundReminderSuppressed _: Bool?
    ) async throws -> TrailCaptureSettings {
        throw TrailClientError(code: .capabilityUnavailable, message: "Capture settings are unavailable here.")
    }
}

/// Clients without the platform setup surface (test and benchmark doubles) answer unavailable.
extension TrailMCPClient {
    func platformSetup() async throws -> TrailPlatformSetupSnapshot {
        throw TrailClientError(code: .capabilityUnavailable, message: "Platform setup is unavailable here.")
    }

    func startPlatformSetup(
        platform _: DevicePlatform,
        confirm _: Bool,
        build _: String?,
        model _: String?,
        acceptedLicenses _: [String],
        systemVersion _: String?,
        deviceName _: String?,
        components _: [String]
    ) async throws -> TrailPlatformSetupJob {
        throw TrailClientError(code: .capabilityUnavailable, message: "Platform setup is unavailable here.")
    }

    func platformSetupLicense(platform _: DevicePlatform, id _: String) async throws -> TrailPlatformSetupLicenseText {
        throw TrailClientError(code: .capabilityUnavailable, message: "Platform setup is unavailable here.")
    }

    func cancelPlatformSetup(platform _: DevicePlatform) async throws -> TrailPlatformSetupJob? {
        throw TrailClientError(code: .capabilityUnavailable, message: "Platform setup is unavailable here.")
    }

    func detectPlatformSetup() async throws -> TrailPlatformSetupSnapshot {
        throw TrailClientError(code: .capabilityUnavailable, message: "Platform setup is unavailable here.")
    }
}

/// Clients without a known-device registry (test and benchmark doubles) answer unavailable.
extension TrailMCPClient {
    func forgetDevice(deviceID _: String) async throws -> DeviceForgetReceipt {
        throw TrailClientError(code: .capabilityUnavailable, message: "Forgetting devices is unavailable here.")
    }

    func deleteDevice(deviceID _: String) async throws -> DeviceDeleteReceipt {
        throw TrailClientError(code: .capabilityUnavailable, message: "Deleting devices is unavailable here.")
    }
}

/// Clients without the device use axis (test and benchmark doubles) answer unavailable.
extension TrailMCPClient {
    func useDevice(deviceID _: String) async throws -> DeviceUseReceipt {
        throw TrailClientError(code: .capabilityUnavailable, message: "Using devices is unavailable here.")
    }

    func releaseDevice(deviceID _: String) async throws -> DeviceUseReleaseReceipt {
        throw TrailClientError(code: .capabilityUnavailable, message: "Releasing devices is unavailable here.")
    }

    func takeOverDevice(deviceID _: String) async throws -> DeviceTakeOverReceipt {
        throw TrailClientError(code: .capabilityUnavailable, message: "Taking devices over is unavailable here.")
    }

    func deviceControl(deviceID _: String) async throws -> DeviceControlState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Reading device control is unavailable here.")
    }

    func releaseDeviceControl(deviceID _: String) async throws -> DeviceControlReleaseReceipt {
        throw TrailClientError(code: .capabilityUnavailable, message: "Releasing device control is unavailable here.")
    }

    func physicalDevicePreferences() async throws -> PhysicalDevicePreferences {
        throw TrailClientError(code: .capabilityUnavailable, message: "Physical device settings are unavailable here.")
    }

    func setPhysicalDevicePreferences(_: PhysicalDevicePreferences) async throws -> PhysicalDevicePreferences {
        throw TrailClientError(code: .capabilityUnavailable, message: "Physical device settings are unavailable here.")
    }
}

/// Clients without the device frame repair surface (test and benchmark doubles) answer unavailable.
extension TrailMCPClient {
    func diagnoseDeviceFrame(deviceID _: String) async throws -> DeviceShellFrameDiagnosisReport {
        throw TrailClientError(code: .capabilityUnavailable, message: "Device frame diagnosis is unavailable here.")
    }

    func repairDeviceFrame(deviceID _: String, confirm _: Bool) async throws -> DeviceShellFrameRepairReport {
        throw TrailClientError(code: .capabilityUnavailable, message: "Device frame repair is unavailable here.")
    }
}
