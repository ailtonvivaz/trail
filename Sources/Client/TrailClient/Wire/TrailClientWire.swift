import Foundation

/// The full wire of the Mac's own daemon: the core operations (`TrailClientCoreWire`) and every other
/// REST operation of the contract.
protocol TrailClientWire: TrailClientCoreWire {
    func remoteAccess(asApprover: Bool) async throws -> TrailRemoteAccessStatus
    func changeRemoteAccess(enabled: Bool) async throws -> TrailRemoteAccessStatus
    func startRemotePairingSession(kind: TrailRemotePairingSecretKind) async throws -> TrailRemotePairingSession
    func decideRemotePairing(requestID: String, allow: Bool, code: String?) async throws -> TrailRemoteAccessStatus
    func markRemotePairingShown(requestID: String) async throws -> TrailRemoteAccessStatus
    func resumeNearbyPairing() async throws -> TrailRemoteAccessStatus
    func revokeRemoteClient(clientID: String) async throws -> TrailRemoteAccessStatus
    func networkSharing() async throws -> TrailNetworkSharingStatus
    func changeNetworkSharing(_ change: TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus
    func startNetworkSharingInvitation() async throws -> TrailNetworkSharingInvitation
    func endNetworkSharingInvitations() async throws
    func hostReadiness() async throws -> HostReadinessReport
    func devices() async throws -> DeviceList
    func appInstances() async throws -> AppInstanceList
    func openAppInstance(build: String, loopbackPort: UInt16?, deviceSound: Bool?, metro: Bool, foldable: Bool, offline: Bool?) async throws -> AppInstanceReceipt
    func discardAppInstance(deviceID: String) async throws -> AppInstanceList
    func simulatorProfileCatalog() async throws -> TrailSimulatorProfileCatalog
    func simulatorProfile(
        deviceID: String?,
        bundleID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> TrailSimulatorProfile
    func changeSimulatorProfile(
        _ change: TrailSimulatorProfileChange,
        deviceID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> TrailSimulatorProfile
    func measureSimulatorProfile(
        deviceID: String,
        topCount: Int,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> TrailSimulatorMeasurement
    func prepareDevice(deviceID: String, confirm: Bool) async throws -> DevicePrepareReceipt
    func forgetDevice(deviceID: String) async throws -> DeviceForgetReceipt
    func deleteDevice(deviceID: String) async throws -> DeviceDeleteReceipt
    func physicalDevicePreferences() async throws -> PhysicalDevicePreferences
    func setPhysicalDevicePreferences(_ preferences: PhysicalDevicePreferences) async throws -> PhysicalDevicePreferences
    func sessions() async throws -> SessionList
    func probeSession(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> SessionProbeResult
    func toolCapabilities(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ToolCapabilityReport
    func presentDevice(deviceID: String) async throws -> DevicePresentationResult
    func deviceDrivers(deviceID: String) async throws -> DeviceDrivers
    func deviceRotationLock(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceRotationLockResult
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
    func protectedScreen(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ProtectedScreenResult
    func changeDeviceOrientation(
        deviceID: String,
        orientation: DevicePhysicalOrientation,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceOrientationChangeResult
    func startCapture(
        deviceID: String,
        kind: CaptureKind,
        applicationID: String?,
        deviceSound: Bool?,
        fullPage: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CaptureResult
    func stopCapture(captureID: String) async throws -> CaptureResult
    func appendCaptureViews(deviceID: String, views: [CaptureView]) async throws -> Int
    func listCaptures(deviceID: String?, kind: CaptureKind?) async throws -> CaptureListResult
    func readCapture(_ reference: CaptureReference) async throws -> CaptureResult
    func importCapture(path: String) async throws -> CaptureImportResult
    func exportCapture(_ reference: CaptureReference, options: CaptureExportOptions) async throws -> CaptureExportResult
    func deleteCaptures(captureIDs: [String]) async throws -> CaptureDeleteResult
    func listCrashes(_ query: CrashListQuery) async throws -> CrashListResult
    func readCrash(_ reference: String, detail: CrashDetail, waitMilliseconds: Int?) async throws -> CrashReadResult
    func exportCrash(_ reference: String, directory: String) async throws -> CrashExportResult
    func deleteCrashes(_ deletion: CrashDeletion) async throws -> CrashDeleteResult
    func listApplications(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ApplicationList
    func applicationContext(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ApplicationContextSnapshot
    func applicationIcon(
        deviceID: String,
        applicationID: String,
        revisionHint: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ApplicationIconResult
    func applicationDetails(
        deviceID: String,
        applicationID: String?,
        includeDataSize: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ApplicationDetails
    func exportApplication(
        deviceID: String,
        applicationID: String?,
        destination: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ApplicationExport
    func savedDeepLinks(applicationID: String) async throws -> SavedDeepLinkCollection
    func saveDeepLink(
        applicationID: String,
        name: String,
        url: URL,
    ) async throws -> SavedDeepLinkCollection
    func deleteSavedDeepLink(
        applicationID: String,
        linkID: String,
    ) async throws -> SavedDeepLinkDeletion
    func sendPush(
        deviceID: String,
        applicationID: String,
        payload: Data,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> SimulatedPushReceipt
    func performApplicationOperation(
        deviceID: String,
        operation: ClientApplicationOperation,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ApplicationOperationReceipt
    func readLogBackfill(
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        limit: Int,
        lookbackSeconds: Int,
        source: LogSource?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LogBackfillResult
    func exportLogArchive(
        deviceID: String,
        lookbackSeconds: Int?,
        destinationDirectory: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LogArchiveExport
    func samplePerformance(
        deviceID: String,
        applicationID: String?,
        processID: Int?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> PerformanceSample
    func listAppDataSources(
        deviceID: String,
        applicationID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AppDataSourceList
    func readAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AppDataContentResult
    func readAppDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AppDataTableResult
    func setLocation(
        deviceID: String,
        latitude: Double,
        longitude: Double,
        place: LocationPlace?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LocationMutationResult
    func clearLocation(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LocationMutationResult
    func currentLocation(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LocationReadbackResult
    func locationPlaces() async throws -> LocationPlacesSnapshot
    func upsertLocationPlace(_ place: SavedLocationPlace) async throws -> LocationPlacesSnapshot
    func deleteLocationPlace(id: UUID) async throws -> LocationPlacesSnapshot
    func setLocationPlacePinned(id: UUID, pinned: Bool) async throws -> LocationPlacesSnapshot
    func searchLocationPlaces(
        deviceID: String?,
        query: String,
        limit: Int?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LocationSearchResult
    func startLocationTrip(
        deviceID: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LocationTripStatus
    func locationTrip(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LocationTripStatus
    // Scenario.
    func validateScenario(source: String, fileName: String) async throws -> TrailScenarioValidation
    func startScenarioRun(
        deviceID: String,
        source: String,
        fileName: String,
        environment: [String: String],
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> TrailScenarioRunStart
    func readScenarioRun(_ selector: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult
    func cancelScenarioRun(_ selector: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult
    // Action batches and assertions.
    func runActionBatch(
        deviceID: String,
        batchID: String,
        steps: [TrailActionBatchStep],
        secrets: [String: String],
        clientKind: TrailClientKind,
        clientInstanceID: String,
        agentEvidence: Bool
    ) async throws -> TrailActionBatchResult
    func readActionBatch(batchID: String) async throws -> TrailActionBatchDetail
    func cancelActionBatch(batchID: String) async throws -> TrailActionBatchResult
    func assertElement(
        deviceID: String,
        applicationID: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds: UInt64,
        pollIntervalMilliseconds: UInt64?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        agentEvidence: Bool
    ) async throws -> TrailElementAssertion
    func scenarioSchema() async throws -> Data
    func quitSettings() async throws -> TrailQuitSettings
    func changeQuitSettings(
        keepInMenuBar: Bool?,
        devicesOnQuit: TrailQuitDevicesPolicy?
    ) async throws -> TrailQuitSettings
    func captureSettings() async throws -> TrailCaptureSettings
    func changeCaptureSettings(
        recordsDeviceSound: Bool?,
        soundReminderSuppressed: Bool?
    ) async throws -> TrailCaptureSettings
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
    func removePlatformComponent(
        platform: DevicePlatform,
        component: String,
        confirm: Bool
    ) async throws -> TrailPlatformSetupJob
    func platformSetupLicense(platform: DevicePlatform, id: String) async throws -> TrailPlatformSetupLicenseText
    func cancelPlatformSetup(platform: DevicePlatform, component: String?) async throws -> TrailPlatformSetupJob?
    func detectPlatformSetup() async throws -> TrailPlatformSetupSnapshot

    func toolsets() async throws -> TrailToolsetSettings
    func setToolsets(_ enabled: Set<TrailToolset>) async throws -> TrailToolsetSettings
    func controlLocationTrip(
        deviceID: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> LocationTripStatus
    func listAppPermissions(
        deviceID: String,
        bundleID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AppPermissionsResult
    func setAppPermission(
        deviceID: String,
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AppPermissionsResult
    func resetAppPermissions(
        deviceID: String,
        bundleID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AppPermissionsResult
    func detectBiometricPrompt(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> BiometricPromptResult
    func biometricEnrollment(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> BiometricEnrollmentResult
    func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> BiometricEnrollmentResult
    func respondToBiometricPrompt(
        deviceID: String,
        outcome: BiometricMatchOutcome,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> BiometricMatchResult
    func readClipboard(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ClipboardReadResult
    func writeClipboard(
        deviceID: String,
        text: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ClipboardWriteResult
    func captureAccessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail,
        applicationID: String?,
        include: Set<AccessibilityTreeLayer>,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AccessibilityTreeResult
    func accessibilityHitTest(
        deviceID: String,
        point: NormalizedPoint,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AccessibilityHitTestResult
    func readAccessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AccessibilitySettingsResult
    func applyAccessibilitySetting(
        deviceID: String,
        key: AccessibilitySettingKey,
        value: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AccessibilitySettingMutationResult
    func restartAccessibilityService(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AccessibilityServiceRestartResult
    func restoreAccessibilitySettings(
        deviceID: String,
        settings: [AccessibilitySettingState],
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> AccessibilitySettingsResult
    func configureNetworkProxy(
        deviceID: String,
        configuration: NetworkProxyConfiguration,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> NetworkProxyConfigurationResult
    func clearNetworkProxy(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> NetworkProxyClearResult
    func probeNetworkProxy(
        deviceID: String,
        trafficID: String,
        applicationID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> NetworkProxyProbeResult
    func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String?,
        javascriptOnly: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> NetworkTrafficState
    func networkTrafficState(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> NetworkTrafficState
    func reactNativeStatus(
        deviceID: String,
        applicationID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ReactNativeStatus
    func reconnectReactNative(
        deviceID: String,
        applicationID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ReactNativeStatus
    func stopNetworkTraffic(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> NetworkTrafficState
    func readNetworkBody(
        trafficID: String,
        reference: NetworkBodyReference
    ) async throws -> NetworkBodyReadResult
    func exportNetworkHAR(trafficID: String) async throws -> NetworkHARExportResult
    func readNetworkEventBackfill(
        trafficID: String,
        limit: Int
    ) async throws -> NetworkEventBackfillResult
    func applyNetworkCondition(
        trafficID: String,
        condition: NetworkCondition
    ) async throws -> NetworkConditionState
    func networkConditionState(trafficID: String) async throws -> NetworkConditionState
    func clearNetworkCondition(trafficID: String) async throws -> NetworkConditionState
    func reconcileNetworkCondition(trafficID: String) async throws -> NetworkConditionState
    func queryNetworkFlows(
        deviceID: String?,
        trafficID: String,
        operation: NetworkFlowQueryOperation,
        flowID: String?,
        limit: Int,
        filter: NetworkFlowQueryFilter,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> NetworkFlowQueryResult
    func microphonePresets(applicationID: String) async throws -> MicrophonePresetCollection
    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws -> MicrophonePresetCollection
    func deleteMicrophonePreset(id: String, applicationID: String) async throws -> MicrophonePresetCollection
    func microphone(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneState
    func setMicrophone(
        _ selection: MicrophoneSelection,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneState
    func soundOutput(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> SoundOutputState
    func changeSoundOutput(
        _ change: SoundOutputChange,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> SoundOutputState
    func microphoneDriver(
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneDriverState
    func changeMicrophoneDriver(
        _ action: MicrophoneDriverAction,
        restartSimulators: Bool,
        confirmedSimulatorIDs: [String]?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> MicrophoneDriverState
    func describeCamera(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraDescriptionResult
    func hostCameras(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> HostCameraCatalogResult
    func setCameraSource(
        deviceID: String,
        selection: CameraSourceSelection,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraMutationResult
    func clearCamera(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraMutationResult
    func cameraRuntimeHealth(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraRuntimeHealthResult
    func restartCameraRuntime(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraMutationResult
    func releaseCameraRuntime(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraMutationResult
    func confirmCameraActive(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraActivationConfirmationResult
    func captureCameraPreview(
        deviceID: String,
        request: CameraPreviewRequest,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraPreviewResult
    func readCameraCodes(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> CameraCodesResult
    func diagnoseDeviceFrame(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceShellFrameDiagnosisReport
    func repairDeviceFrame(
        deviceID: String,
        confirm: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceShellFrameRepairReport
    func captureScreenImage(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> ScreenCapture
    func capturePerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
    ) async throws -> PerceptionSnapshot
    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> PerceptionSnapshot
    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        include: Set<PerceptionLayer>,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> PerceptionSnapshot
    /// `POST /v0/scrolls`.
    func scroll(
        deviceID: String,
        request: ScrollRequest,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        agentEvidence: Bool
    ) async throws -> ScrollResult
    func waitForSynchronization(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?,
    ) async throws -> SynchronizationWaitResult
    func waitForAgentSynchronization(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?
    ) async throws -> SynchronizationWaitResult
    /// `policy.mode` is `element`.
    func waitForElement(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        policy: InputCompletionPolicy,
        condition: ElementWaitCondition,
        agentEvidence: Bool
    ) async throws -> SynchronizationWaitResult
    func shutdown() async throws -> DaemonShutdownResult
}

extension TrailClientWire {
    func deleteDevice(deviceID _: String) async throws -> DeviceDeleteReceipt {
        throw TrailClientError(
            code: .internal,
            message: "No device delete operation was configured."
        )
    }

    func deviceDrivers(deviceID _: String) async throws -> DeviceDrivers {
        throw TrailClientError(code: .capabilityUnavailable, message: "Device driver reads are unavailable.")
    }

    func waitForElement(
        deviceID _: String,
        applicationID _: String?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
        policy _: InputCompletionPolicy,
        condition _: ElementWaitCondition,
        agentEvidence _: Bool
    ) async throws -> SynchronizationWaitResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Element waits are unavailable.")
    }

    func reactNativeStatus(
        deviceID _: String,
        applicationID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> ReactNativeStatus {
        throw TrailClientError(code: .capabilityUnavailable, message: "React Native inspection is unavailable.")
    }

    func reconnectReactNative(
        deviceID _: String,
        applicationID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> ReactNativeStatus {
        throw TrailClientError(code: .capabilityUnavailable, message: "React Native inspection is unavailable.")
    }

    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> PerceptionSnapshot {
        try await capturePerceptionSnapshot(
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    /// A wire without layers (a test double) reads the lean projection.
    func captureAgentPerceptionSnapshot(
        deviceID: String,
        applicationID: String?,
        include _: Set<PerceptionLayer>,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> PerceptionSnapshot {
        try await captureAgentPerceptionSnapshot(
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID
        )
    }

    func scroll(
        deviceID _: String,
        request _: ScrollRequest,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
        agentEvidence _: Bool
    ) async throws -> ScrollResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Scrolling is unavailable.")
    }

    func waitForAgentSynchronization(
        deviceID: String,
        applicationID: String?,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?
    ) async throws -> SynchronizationWaitResult {
        try await waitForSynchronization(
            deviceID: deviceID,
            applicationID: applicationID,
            clientKind: clientKind,
            clientInstanceID: clientInstanceID,
            policy: policy,
            baseline: baseline,
            visualBaseline: visualBaseline
        )
    }

    func prepareDevice(deviceID _: String, confirm _: Bool) async throws -> DevicePrepareReceipt {
        throw TrailClientError(
            code: .internal,
            message: "No device prepare operation was configured."
        )
    }

    func forgetDevice(deviceID _: String) async throws -> DeviceForgetReceipt {
        throw TrailClientError(
            code: .internal,
            message: "No device forget operation was configured."
        )
    }

    func diagnoseDeviceFrame(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> DeviceShellFrameDiagnosisReport {
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device frame diagnosis is unavailable."
        )
    }

    func repairDeviceFrame(
        deviceID _: String,
        confirm _: Bool,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> DeviceShellFrameRepairReport {
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "Device frame repair is unavailable."
        )
    }

    func readClipboard(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> ClipboardReadResult {
        throw TrailClientError(code: .internal, message: "No clipboard read operation was configured.")
    }

    func writeClipboard(
        deviceID _: String,
        text _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> ClipboardWriteResult {
        throw TrailClientError(code: .internal, message: "No clipboard write operation was configured.")
    }

    func detectBiometricPrompt(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> BiometricPromptResult {
        throw TrailClientError(code: .internal, message: "No biometric prompt operation was configured.")
    }

    func biometricEnrollment(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> BiometricEnrollmentResult {
        throw TrailClientError(code: .internal, message: "No biometric enrollment operation was configured.")
    }

    func setBiometricEnrollment(
        deviceID _: String,
        enrolled _: Bool,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> BiometricEnrollmentResult {
        throw TrailClientError(code: .internal, message: "No biometric enrollment mutation was configured.")
    }

    func respondToBiometricPrompt(
        deviceID _: String,
        outcome _: BiometricMatchOutcome,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> BiometricMatchResult {
        throw TrailClientError(code: .internal, message: "No biometric response operation was configured.")
    }

    func exportLogArchive(
        deviceID _: String,
        lookbackSeconds _: Int?,
        destinationDirectory _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> LogArchiveExport {
        throw TrailClientError(code: .internal, message: "No log archive export operation was configured.")
    }

    func samplePerformance(
        deviceID _: String,
        applicationID _: String?,
        processID _: Int?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> PerformanceSample {
        throw TrailClientError(
            code: .internal,
            message: "No performance sample operation was configured.",
        )
    }

    func configureNetworkProxy(
        deviceID _: String,
        configuration _: NetworkProxyConfiguration,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> NetworkProxyConfigurationResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network is unavailable.")
    }

    func clearNetworkProxy(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> NetworkProxyClearResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network is unavailable.")
    }

    func probeNetworkProxy(
        deviceID _: String,
        trafficID _: String,
        applicationID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> NetworkProxyProbeResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network is unavailable.")
    }

    func startNetworkTraffic(
        deviceID _: String,
        applicationID _: String,
        trafficID _: String?,
        javascriptOnly _: Bool,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> NetworkTrafficState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network capture is unavailable.")
    }

    func networkTrafficState(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> NetworkTrafficState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network capture is unavailable.")
    }

    func stopNetworkTraffic(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String,
    ) async throws -> NetworkTrafficState {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network capture is unavailable.")
    }

    func queryNetworkFlows(
        deviceID _: String?,
        trafficID _: String,
        operation _: NetworkFlowQueryOperation,
        flowID _: String?,
        limit _: Int,
        filter _: NetworkFlowQueryFilter,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> NetworkFlowQueryResult {
        throw TrailClientError(code: .capabilityUnavailable, message: "Network flow queries are unavailable.")
    }
}

protocol TrailClientWireFactory: Sendable {
    func makeClient(for endpoint: DaemonEndpoint) -> any TrailClientWire
}

struct SystemTrailClientWireFactory: TrailClientWireFactory {
    func makeClient(for endpoint: DaemonEndpoint) -> any TrailClientWire {
        OpenAPIWireClient(endpoint: endpoint)
    }
}

/// Lets a local client reach the core operations through its full wire (which forwards them to
/// `CoreOpenAPIWire`), so one factory, and one test fake, serves both.
struct HostBackedCoreWireFactory: TrailClientCoreWireFactory {
    let host: any TrailClientWireFactory

    func makeCoreClient(for endpoint: DaemonEndpoint) -> any TrailClientCoreWire {
        host.makeClient(for: endpoint)
    }
}
