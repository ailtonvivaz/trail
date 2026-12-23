import Foundation
import Synchronization
import TrailClient
import TrailInstallation

@testable import TrailMCP

enum FakeTrailMCPClientError: Error {
    case unimplemented
}

actor FakeTrailMCPClient: TrailMCPClient {
    func simulatorProfileCatalog() async throws -> TrailSimulatorProfileCatalog {
        try await handlers.simulatorProfileCatalog()
    }

    func simulatorProfile(deviceID: String?, bundleID: String?) async throws -> TrailSimulatorProfile {
        try await handlers.simulatorProfile(deviceID, bundleID)
    }

    func changeSimulatorProfile(
        _ change: TrailSimulatorProfileChange,
        deviceID: String?
    ) async throws -> TrailSimulatorProfile {
        try await handlers.changeSimulatorProfile(change, deviceID)
    }

    func measureSimulatorProfile(
        deviceID: String,
        topCount: Int
    ) async throws -> TrailSimulatorMeasurement {
        try await handlers.measureSimulatorProfile(deviceID, topCount)
    }

    func performRemoteAccess(_ action: TrailRemoteAccessAction) async throws -> TrailRemoteAccessStatus {
        try await handlers.remoteAccess(action)
    }

    func startNetworkSharingInvitation() async throws -> TrailNetworkSharingInvitation {
        try await handlers.startNetworkSharingInvitation()
    }

    func markingPendingRequestsShown(_ status: TrailRemoteAccessStatus) async -> TrailRemoteAccessStatus {
        await handlers.markingPendingRequestsShown(status)
    }

    func networkSharing() async throws -> TrailNetworkSharingStatus {
        try await handlers.networkSharing()
    }

    func changeNetworkSharing(_ change: TrailNetworkSharingChange) async throws -> TrailNetworkSharingStatus {
        try await handlers.changeNetworkSharing(change)
    }

    func validateScenario(source: String, fileName: String) async throws -> TrailScenarioValidation {
        try await handlers.validateScenario(source, fileName)
    }

    func startScenarioRun(
        deviceID: String, source: String, fileName: String, environment: [String: String]
    ) async throws -> TrailScenarioRunStart {
        try await handlers.startScenarioRun(deviceID, source)
    }

    func runActionBatch(
        deviceID: String,
        steps: [TrailActionBatchStep],
        secrets: [String: String],
        batchID _: String,
        agentEvidence _: Bool
    ) async throws -> TrailActionBatchResult {
        try await handlers.runActionBatch(deviceID, steps, secrets)
    }

    func readActionBatch(batchID: String) async throws -> TrailActionBatchDetail {
        try await handlers.readActionBatch(batchID)
    }

    func assertElement(
        deviceID: String,
        applicationID _: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds _: UInt64,
        pollIntervalMilliseconds _: UInt64?,
        agentEvidence _: Bool
    ) async throws -> TrailElementAssertion {
        try await handlers.assertElement(deviceID, condition)
    }

    struct Handlers: Sendable {
        var runActionBatch: @Sendable (String, [TrailActionBatchStep], [String: String]) async throws
            -> TrailActionBatchResult = { _, _, _ in throw FakeTrailMCPClientError.unimplemented }
        var readActionBatch: @Sendable (String) async throws -> TrailActionBatchDetail = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var assertElement: @Sendable (String, ElementWaitCondition) async throws -> TrailElementAssertion = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var validateScenario: @Sendable (String, String) async throws -> TrailScenarioValidation = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var startScenarioRun: @Sendable (String, String) async throws -> TrailScenarioRunStart = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }

        var remoteAccess: @Sendable (TrailRemoteAccessAction) async throws -> TrailRemoteAccessStatus = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var networkSharing: @Sendable () async throws -> TrailNetworkSharingStatus = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var changeNetworkSharing: @Sendable (TrailNetworkSharingChange) async throws
            -> TrailNetworkSharingStatus = { _ in throw FakeTrailMCPClientError.unimplemented }
        var startNetworkSharingInvitation: @Sendable () async throws -> TrailNetworkSharingInvitation = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var markingPendingRequestsShown: @Sendable (TrailRemoteAccessStatus) async -> TrailRemoteAccessStatus = { $0 }
        var devices: @Sendable () async throws -> DeviceList = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var simulatorProfileCatalog: @Sendable () async throws
            -> TrailSimulatorProfileCatalog = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var simulatorProfile: @Sendable (String?, String?) async throws -> TrailSimulatorProfile = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var changeSimulatorProfile: @Sendable (
            TrailSimulatorProfileChange,
            String?
        ) async throws -> TrailSimulatorProfile = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var measureSimulatorProfile: @Sendable (
            String,
            Int
        ) async throws -> TrailSimulatorMeasurement = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var sessions: @Sendable () async throws -> SessionList = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var observeDevices: @Sendable () -> AsyncThrowingStream<TrailObserved<DeviceList>, any Error> = {
            AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
        }
        var observeSessions: @Sendable () -> AsyncThrowingStream<TrailObserved<[SessionSnapshot]>, any Error> = {
            AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
        }
        var observeApplicationContext: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<ApplicationContextSnapshot>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeAppPermissions: @Sendable (String, String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppPermissionsResult>>, any Error> = { _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeMicrophone: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<MicrophoneState>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeMicrophonePresets: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<MicrophonePresetCollection>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeCamera: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<CameraRuntimeHealthResult>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeLocationTrip: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<LocationTripStatus>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeScreenReader: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderStateResult>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeScreenReaderCursor: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderReadResult>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeNetworkCondition: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkConditionState>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeHostCameras: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<HostCameraCatalogResult>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeScreenGeometry: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenInfo>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeLocation: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<LocationReadbackResult>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeDeepLinks: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<SavedDeepLinkCollection>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeAppDataSources: @Sendable (String, String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataSourceList>>, any Error> = { _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeAppDataContent: @Sendable (String, String, String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataContentResult>>, any Error> = { _, _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeAppDataTable: @Sendable (String, String, String, String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataTableResult>>, any Error> = { _, _, _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeLocationPlaces: @Sendable ()
            -> AsyncThrowingStream<TrailObserved<LocationPlacesSnapshot>, any Error> = {
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observePerception: @Sendable (String, String, Int?)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerceptionSnapshot>>, any Error> = { _, _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeAccessibilityTree: @Sendable (String, AccessibilityTreeDetail, String?, Set<AccessibilityTreeLayer>, Int?)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilityTreeResult>>, any Error> = { _, _, _, _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeScreenGate: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<ScreenGate>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeFold: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceFoldResult>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observePerformance: @Sendable (String, String?, Int?)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerformanceSample>>, any Error> = { _, _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeSimulatorServices: @Sendable (String, String?)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<TrailSimulatorProfile>>, any Error> = { _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeAccessibilitySettings: @Sendable (String, AccessibilitySettingsReadMode)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilitySettingsResult>>, any Error> = { _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeReactNative: @Sendable (String, String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ReactNativeStatus>>, any Error> = { _, _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeNetworkTraffic: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkTrafficState>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeBiometricEnrollment: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<BiometricEnrollmentResult>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeApplications: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ApplicationList>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeRegional: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<RegionalSettingsResult>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeRotationLock: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceRotationLockResult>>, any Error> = { _ in
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeDevicePairings: @Sendable ()
            -> AsyncThrowingStream<TrailObserved<PhysicalDevicePairingList>, any Error> = {
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeCaptures: @Sendable ()
            -> AsyncThrowingStream<TrailObserved<CaptureListResult>, any Error> = {
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var observeCommandLink: @Sendable ()
            -> AsyncThrowingStream<TrailObserved<CommandLinkState>, any Error> = {
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var commandLinkReport: @Sendable () throws -> TrailCommandLinkReport = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var changeCommandLink: @Sendable (TrailCommandLinkAction) throws -> TrailCommandLinkReport = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var probeSession: @Sendable (String) async throws -> SessionProbeResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var screenInfo: @Sendable (String) async throws -> ScreenInfo = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var startCapture: @Sendable (String, CaptureKind, String?, Bool?) async throws -> CaptureResult = { _, _, _, _ in
            throw TrailClientError(code: .internal, message: "No Capture start was configured.")
        }
        var stopCapture: @Sendable (String) async throws -> CaptureResult = { _ in
            throw TrailClientError(code: .internal, message: "No Capture stop was configured.")
        }
        var listCaptures: @Sendable (String?, CaptureKind?) async throws -> CaptureListResult = { _, _ in
            throw TrailClientError(code: .internal, message: "No Capture list was configured.")
        }
        var listCrashes: @Sendable (CrashListQuery) async throws -> CrashListResult = { _ in
            throw TrailClientError(code: .internal, message: "No crash list was configured.")
        }
        var readCrash: @Sendable (String, CrashDetail, Duration?) async throws -> CrashReadResult = { _, _, _ in
            throw TrailClientError(code: .internal, message: "No crash read was configured.")
        }
        var exportCapture: @Sendable (CaptureReference, CaptureExportOptions) async throws -> CaptureExportResult = { _, _ in
            throw TrailClientError(code: .internal, message: "No Capture export was configured.")
        }
        var readCapture: @Sendable (CaptureReference) async throws -> CaptureResult = { _ in
            throw TrailClientError(code: .internal, message: "No Capture read was configured.")
        }
        var importCapture: @Sendable (String) async throws -> CaptureImportResult = { _ in
            throw TrailClientError(code: .internal, message: "No Capture import was configured.")
        }
        var deleteCaptures: @Sendable ([String]) async throws -> CaptureDeleteResult = { _ in
            throw TrailClientError(code: .internal, message: "No Capture delete was configured.")
        }
        var captureScreenImage: @Sendable (String) async throws -> ScreenCapture = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var protectedScreen: @Sendable (String) async throws -> ProtectedScreenResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var capturePerceptionSnapshot:
            @Sendable (String, String?) async throws -> PerceptionSnapshot = {
                _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var performInput:
            @Sendable (String, InputAction, String?, InputCompletionPolicy) async throws ->
                ActionReceipt = { _, _, _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var waitForSynchronization:
            @Sendable (
                String,
                String?,
                InputCompletionPolicy,
                ObservationReference?,
                VisualObservationReference?
            ) async throws -> SynchronizationWaitResult = { _, _, _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var waitForElement:
            @Sendable (FakeElementWait) async throws -> SynchronizationWaitResult = { _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var scroll: @Sendable (FakeScroll) async throws -> ScrollResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var openScreenStreamProbe:
            @Sendable (String) async throws -> any TrailMCPScreenStreamHandle = {
                _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var toolCapabilities: @Sendable (String) async throws -> ToolCapabilityReport = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var readLogBackfill:
            @Sendable (String, LogBackfillScope, String?, Int, Int) async throws ->
                LogBackfillResult = { _, _, _, _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var exportLogArchive: @Sendable (String, Int?, String) async throws -> LogArchiveExport = {
            _, _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var samplePerformance: @Sendable (String, String?, Int?) async throws -> PerformanceSample =
            {
                _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var listAppDataSources: @Sendable (String, String) async throws -> AppDataSourceList = {
            _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var readAppDataContent:
            @Sendable (String, String, String) async throws -> AppDataContentResult = { _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var readAppDataTable:
            @Sendable (String, String, String, String, Int, Int, Bool) async throws ->
                AppDataTableResult = { _, _, _, _, _, _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var captureAccessibilityTree:
            @Sendable (String, AccessibilityTreeDetail, String?) async throws -> AccessibilityTreeResult = {
                _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var accessibilityHitTest:
            @Sendable (String, NormalizedPoint) async throws -> AccessibilityHitTestResult = {
                _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var accessibilitySettings:
            @Sendable (String, AccessibilitySettingsReadMode) async throws ->
                AccessibilitySettingsResult = { _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var applyAccessibilitySetting:
            @Sendable (String, AccessibilitySettingKey, String) async throws ->
                AccessibilitySettingMutationResult = { _, _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var restoreAccessibilitySettings:
            @Sendable (String, [AccessibilitySettingState]) async throws ->
                AccessibilitySettingsResult = { _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var restartAccessibilityService:
            @Sendable (String) async throws -> AccessibilityServiceRestartResult = { _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var setLocation: @Sendable (String, Double, Double, LocationPlace?) async throws -> LocationMutationResult =
            {
                _, _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var clearLocation: @Sendable (String) async throws -> LocationMutationResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var deviceFold: @Sendable (String) async throws -> DeviceFoldResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var changeDeviceFold:
            @Sendable (String, DeviceFoldTarget, Int?) async throws -> DeviceFoldChangeResult = {
                _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var deviceRotationLock: @Sendable (String) async throws -> DeviceRotationLockResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var setDeviceRotationLock: @Sendable (String, Bool) async throws -> DeviceRotationLockResult = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var startPhysicalDevicePairing: @Sendable (
            PhysicalDevicePairingMethod, String?, String?
        ) async throws -> PhysicalDevicePairingTicket = { _, _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var physicalDevicePairing: @Sendable (String) async throws -> PhysicalDevicePairingTicket = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var cancelPhysicalDevicePairing: @Sendable (String) async throws -> PhysicalDevicePairing = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var connectPhysicalDevice: @Sendable (String) async throws -> PhysicalDeviceConnectionResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var disconnectPhysicalDevice: @Sendable (String) async throws -> PhysicalDeviceConnectionResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var disconnectDeviceWifi: @Sendable (String) async throws -> PhysicalDeviceConnectionResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var useDeviceOverWifi: @Sendable (String) async throws -> PhysicalDeviceConnectionResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var forgetDevice: @Sendable (String) async throws -> DeviceForgetReceipt = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var deleteDevice: @Sendable (String) async throws -> DeviceDeleteReceipt = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var useDevice: @Sendable (String) async throws -> DeviceUseReceipt = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var releaseDevice: @Sendable (String) async throws -> DeviceUseReleaseReceipt = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var deviceControl: @Sendable (String) async throws -> DeviceControlState = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var releaseDeviceControl: @Sendable (String) async throws -> DeviceControlReleaseReceipt = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var takeOverDevice: @Sendable (String) async throws -> DeviceTakeOverReceipt = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var physicalDevicePreferences: @Sendable () async throws -> PhysicalDevicePreferences = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var setPhysicalDevicePreferences:
            @Sendable (PhysicalDevicePreferences) async throws -> PhysicalDevicePreferences = { _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var restartADBServer: @Sendable () async throws -> Void = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var changeDeviceOrientation:
            @Sendable (String, DevicePhysicalOrientation) async throws -> DeviceOrientationChangeResult = {
                _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var presentDevice:
            @Sendable (String) async throws -> DevicePresentationResult = { _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var listAppPermissions: @Sendable (String, String) async throws -> AppPermissionsResult = {
            _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var setAppPermission:
            @Sendable (String, String, PermissionKind, PermissionStatus) async throws ->
                AppPermissionsResult = { _, _, _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var resetAppPermissions: @Sendable (String, String) async throws -> AppPermissionsResult = {
            _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var detectBiometricPrompt: @Sendable (String) async throws -> BiometricPromptResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var biometricEnrollment: @Sendable (String) async throws -> BiometricEnrollmentResult = {
            _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var setBiometricEnrollment:
            @Sendable (String, Bool) async throws -> BiometricEnrollmentResult =
                { _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var respondToBiometricPrompt:
            @Sendable (String, BiometricMatchOutcome) async throws -> BiometricMatchResult = {
                _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var readClipboard: @Sendable (String) async throws -> ClipboardReadResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var writeClipboard: @Sendable (String, String) async throws -> ClipboardWriteResult = {
            _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var configureNetworkProxy:
            @Sendable (String, NetworkProxyConfiguration) async throws ->
                NetworkProxyConfigurationResult = { _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var clearNetworkProxy: @Sendable (String) async throws -> NetworkProxyClearResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var probeNetworkProxy:
            @Sendable (String, String, String) async throws -> NetworkProxyProbeResult = {
                _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var startNetworkTraffic:
            @Sendable (String, String, String?, Bool) async throws -> NetworkTrafficState = { _, _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var networkTrafficState: @Sendable (String) async throws -> NetworkTrafficState = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var reactNativeStatus: @Sendable (String, String) async throws -> ReactNativeStatus = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var reconnectReactNative: @Sendable (String, String) async throws -> ReactNativeStatus = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var stopNetworkTraffic: @Sendable (String) async throws -> NetworkTrafficState = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var queryNetworkFlows:
            @Sendable (String?, String, NetworkFlowQueryOperation, String?, Int, NetworkFlowQueryFilter)
                async throws -> NetworkFlowQueryResult = { _, _, _, _, _, _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var soundOutput: @Sendable (String) async throws -> SoundOutputState = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var changeSoundOutput: @Sendable (String, SoundOutputChange) async throws -> SoundOutputState = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var microphone: @Sendable (String) async throws -> MicrophoneState = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var setMicrophone: @Sendable (String, MicrophoneSelection) async throws -> MicrophoneState = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var microphonePresets: @Sendable (String) async throws -> MicrophonePresetCollection = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var saveMicrophonePreset: @Sendable (MicrophonePreset) async throws -> MicrophonePresetCollection = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var deleteMicrophonePreset: @Sendable (String, String) async throws -> MicrophonePresetCollection = { _, _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var describeCamera: @Sendable (String) async throws -> CameraDescriptionResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var setCameraSource:
            @Sendable (String, CameraSourceSelection) async throws -> CameraMutationResult = {
                _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var clearCamera: @Sendable (String) async throws -> CameraMutationResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var cameraRuntimeHealth: @Sendable (String) async throws -> CameraRuntimeHealthResult = {
            _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var restartCameraRuntime: @Sendable (String) async throws -> CameraMutationResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var releaseCameraRuntime: @Sendable (String) async throws -> CameraMutationResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var confirmCameraActive:
            @Sendable (String) async throws -> CameraActivationConfirmationResult =
                { _ in
                    throw FakeTrailMCPClientError.unimplemented
                }
        var captureCameraPreview:
            @Sendable (String, Int?, CameraPreviewFormat) async throws -> CameraPreviewResult = {
                _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var readCameraCodes: @Sendable (String) async throws -> CameraCodesResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var hostCameras: @Sendable (String) async throws -> HostCameraCatalogResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var readNetworkFlowBody:
            @Sendable (String, String, NetworkBodyDirection) async throws -> NetworkBodyReadResult = {
                _, _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var exportNetworkHAR: @Sendable (String) async throws -> NetworkHARExportResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        /// Every conditioner operation answers with the condition state.
        var networkCondition: @Sendable (String) async throws -> NetworkConditionState = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var currentLocation: @Sendable (String) async throws -> LocationReadbackResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var locationPlaces: @Sendable () async throws -> LocationPlacesSnapshot = {
            throw FakeTrailMCPClientError.unimplemented
        }
        /// Every places mutation answers with the places; the invocation records which.
        var locationSearch: @Sendable (String) async throws -> LocationSearchResult = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var locationPlacesMutation: @Sendable () async throws -> LocationPlacesSnapshot = {
            throw FakeTrailMCPClientError.unimplemented
        }
        /// Every trip operation answers with the trip status.
        var locationTrip: @Sendable (String) async throws -> LocationTripStatus = {
            _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var applicationIconImage:
            @Sendable (String, String) async throws -> ApplicationIconResult = { _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        /// Listing and saving answer with the collection; deleting answers with the deletion.
        var savedDeepLinks: @Sendable (String) async throws -> SavedDeepLinkCollection = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var deleteSavedDeepLink:
            @Sendable (String, String) async throws -> SavedDeepLinkDeletion = { _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        var daemonHealth: @Sendable () async throws -> DaemonHealth? = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var hostReadiness: @Sendable () async throws -> HostReadinessReport = {
            throw FakeTrailMCPClientError.unimplemented
        }
        var exportDiagnostics: @Sendable (URL?) async throws -> DiagnosticsExport = { destination in
            DiagnosticsExport(
                path: destination?.path ?? "/tmp/trail-diagnostics.zip",
                sizeBytes: 1_024,
                sections: [.init(name: "logs", status: .collected, detail: "2 files")]
            )
        }
        /// The saved toolsets; the default install has only `basic`.
        var toolsets: @Sendable () async throws -> TrailToolsetSettings = { .default }
        var setToolsets: @Sendable (Set<TrailToolset>) async throws -> TrailToolsetSettings = {
            TrailToolsetSettings(enabled: $0)
        }
        var observeToolsets: @Sendable ()
            -> AsyncThrowingStream<TrailObserved<TrailToolsetSettings>, any Error> = {
                AsyncThrowingStream { $0.finish(throwing: FakeTrailMCPClientError.unimplemented) }
            }
        var changeQuitSettings: @Sendable (Bool?, TrailQuitDevicesPolicy?) async throws -> TrailQuitSettings = {
            TrailQuitSettings(
                keepInMenuBar: $0 ?? TrailQuitSettings.default.keepInMenuBar,
                devicesOnQuit: $1 ?? TrailQuitSettings.default.devicesOnQuit
            )
        }
        var changeCaptureSettings: @Sendable (Bool?, Bool?) async throws -> TrailCaptureSettings = {
            TrailCaptureSettings(
                recordsDeviceSound: $0 ?? TrailCaptureSettings.default.recordsDeviceSound,
                soundReminderSuppressed: $1 ?? TrailCaptureSettings.default.soundReminderSuppressed,
                systemAudioPermission: .notDetermined
            )
        }
        var startDevice: @Sendable (String) async throws -> DeviceStartReceipt = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var stopDevice: @Sendable (String) async throws -> DeviceStopReceipt = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var restartDevice: @Sendable (String) async throws -> DeviceRestartReceipt = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var resolveDeviceModel: @Sendable (String) async throws -> DeviceModelDescriptor = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var listApplications: @Sendable (String) async throws -> ApplicationList = { _ in
            throw FakeTrailMCPClientError.unimplemented
        }
        var applicationContext:
            @Sendable (String) async throws -> ApplicationContextSnapshot = { _ in
                throw FakeTrailMCPClientError.unimplemented
            }
        /// Every application operation answers with a receipt; the invocation records which.
        var applicationOperation:
            @Sendable (String, ApplicationOperation) async throws -> ApplicationOperationReceipt = {
                _, _ in
                throw FakeTrailMCPClientError.unimplemented
            }
    }

    enum Invocation: Hashable, Sendable {
        case devices
        case sessions
        case probeSession(deviceID: String)
        case screenInfo(deviceID: String)
        case captureScreenImage(deviceID: String)
        case protectedScreen(deviceID: String)
        case capturePerceptionSnapshot(deviceID: String, applicationID: String?)
        case performInput(
            deviceID: String,
            action: InputAction,
            actionID: String?,
            completion: InputCompletionPolicy,
            scrollIntoView: Bool = false
        )
        case waitForSynchronization(
            deviceID: String,
            applicationID: String?,
            policy: InputCompletionPolicy,
            baseline: ObservationReference?,
            visualBaseline: VisualObservationReference?
        )
        case openScreenStreamProbe(deviceID: String)
        case toolCapabilities(deviceID: String)
        case readLogBackfill(
            deviceID: String,
            scope: LogBackfillScope,
            applicationID: String?,
            limit: Int,
            lookbackSeconds: Int,
            source: LogSource? = nil
        )
        case exportLogArchive(deviceID: String, lookbackSeconds: Int?, destinationDirectory: String)
        case samplePerformance(deviceID: String, applicationID: String?, processID: Int?)
        case listAppDataSources(deviceID: String, applicationID: String)
        case readAppDataContent(deviceID: String, applicationID: String, sourceID: String)
        case readAppDataTable(
            deviceID: String,
            applicationID: String,
            sourceID: String,
            table: String,
            offset: Int,
            limit: Int,
            includeInternal: Bool
        )
        case captureAccessibilityTree(
            deviceID: String,
            detail: AccessibilityTreeDetail,
            applicationID: String?
        )
        case accessibilityHitTest(deviceID: String, point: NormalizedPoint)
        case accessibilitySettings(deviceID: String, mode: AccessibilitySettingsReadMode)
        case applyAccessibilitySetting(
            deviceID: String,
            key: AccessibilitySettingKey,
            value: String
        )
        case restoreAccessibilitySettings(
            deviceID: String,
            settings: [AccessibilitySettingState]
        )
        case restartAccessibilityService(deviceID: String)
        case setLocation(deviceID: String, latitude: Double, longitude: Double, place: LocationPlace?)
        case clearLocation(deviceID: String)
        case deviceFold(deviceID: String)
        case changeDeviceFold(deviceID: String, target: DeviceFoldTarget, sweepMilliseconds: Int?)
        case changeDeviceOrientation(deviceID: String, orientation: DevicePhysicalOrientation)
        case deviceRotationLock(deviceID: String)
        case setDeviceRotationLock(deviceID: String, automatic: Bool)
        /// The pairing code is a secret: only whether one was given is recorded.
        case startPhysicalDevicePairing(method: PhysicalDevicePairingMethod, hasCode: Bool, address: String?)
        case physicalDevicePairing(id: String)
        case cancelPhysicalDevicePairing(id: String)
        case connectPhysicalDevice(address: String)
        case disconnectPhysicalDevice(address: String)
        case disconnectDeviceWifi(deviceID: String)
        case useDeviceOverWifi(deviceID: String)
        case restartADBServer
        case forgetDevice(deviceID: String)
        case deleteDevice(deviceID: String)
        case useDevice(deviceID: String)
        case releaseDevice(deviceID: String)
        case deviceControl(deviceID: String)
        case releaseDeviceControl(deviceID: String)
        case takeOverDevice(deviceID: String)
        case physicalDevicePreferences
        case setPhysicalDevicePreferences(PhysicalDevicePreferences)
        case presentDevice(deviceID: String)
        case listAppPermissions(deviceID: String, bundleID: String)
        case setAppPermission(
            deviceID: String,
            bundleID: String,
            kind: PermissionKind,
            status: PermissionStatus
        )
        case resetAppPermissions(deviceID: String, bundleID: String)
        case detectBiometricPrompt(deviceID: String)
        case biometricEnrollment(deviceID: String)
        case setBiometricEnrollment(deviceID: String, enrolled: Bool)
        case respondToBiometricPrompt(deviceID: String, outcome: BiometricMatchOutcome)
        case readClipboard(deviceID: String)
        case writeClipboard(deviceID: String, text: String)
        case configureNetworkProxy(
            deviceID: String,
            configuration: NetworkProxyConfiguration
        )
        case clearNetworkProxy(deviceID: String)
        case probeNetworkProxy(deviceID: String, trafficID: String, applicationID: String)
        case startNetworkTraffic(
            deviceID: String,
            applicationID: String,
            trafficID: String?,
            relaunch: Bool = false
        )
        case networkTrafficState(deviceID: String)
        case reactNativeStatus(deviceID: String, applicationID: String)
        case reconnectReactNative(deviceID: String, applicationID: String)
        case stopNetworkTraffic(deviceID: String)
        case queryNetworkFlows(
            deviceID: String?,
            trafficID: String,
            operation: NetworkFlowQueryOperation,
            flowID: String?,
            limit: Int,
            filter: NetworkFlowQueryFilter
        )
        case soundOutput(deviceID: String)
        case changeSoundOutput(deviceID: String, change: SoundOutputChange)
        case microphone(deviceID: String)
        case setMicrophone(deviceID: String, selection: MicrophoneSelection)
        case microphonePresets(applicationID: String)
        case saveMicrophonePreset(MicrophonePreset)
        case deleteMicrophonePreset(id: String, applicationID: String)
        case describeCamera(deviceID: String)
        case setCameraSource(deviceID: String, selection: CameraSourceSelection)
        case clearCamera(deviceID: String)
        case cameraRuntimeHealth(deviceID: String)
        case restartCameraRuntime(deviceID: String)
        case releaseCameraRuntime(deviceID: String)
        case confirmCameraActive(deviceID: String)
        case captureCameraPreview(
            deviceID: String,
            maxWidth: Int?,
            format: CameraPreviewFormat
        )
        case readCameraCodes(deviceID: String)
        case hostCameras(deviceID: String)
        case readNetworkFlowBody(trafficID: String, flowID: String, direction: NetworkBodyDirection)
        case exportNetworkHAR(trafficID: String)
        case networkConditionState(trafficID: String)
        case applyNetworkCondition(trafficID: String, condition: NetworkCondition)
        case clearNetworkCondition(trafficID: String)
        case reconcileNetworkCondition(trafficID: String)
        case currentLocation(deviceID: String)
        case locationPlaces
        case saveLocationPlace(
            id: UUID?,
            name: String,
            detail: String?,
            coordinates: LocationCoordinates,
            placeID: String?,
            pinned: Bool?
        )
        case setLocationPlacePinned(id: UUID, pinned: Bool)
        case searchLocationPlaces(query: String, deviceID: String?, limit: Int?)
        case deleteLocationPlace(id: UUID)
        case startLocationTrip(
            deviceID: String,
            destination: LocationTripDestination,
            mode: LocationTravelMode
        )
        case locationTrip(deviceID: String)
        case controlLocationTrip(
            deviceID: String,
            action: LocationTripControlAction,
            mode: LocationTravelMode?
        )
        case applicationIconImage(deviceID: String, applicationID: String)
        case savedDeepLinks(applicationID: String)
        case saveDeepLink(applicationID: String, name: String, url: URL)
        case deleteSavedDeepLink(applicationID: String, linkID: String)
        case daemonHealth
        case hostReadiness
        case exportDiagnostics(String?, String?)
        case quitSettings
        case captureSettings
        case changeCaptureSettings(recordsDeviceSound: Bool?, soundReminderSuppressed: Bool?)
        case setToolsets(Set<TrailToolset>)
        case changeQuitSettings(keepInMenuBar: Bool?, devicesOnQuit: TrailQuitDevicesPolicy?)
        case startDevice(deviceID: String, coldBoot: Bool)
        case stopDevice(deviceID: String)
        case restartDevice(deviceID: String)
        case resolveDeviceModel(deviceID: String)
        case listApplications(deviceID: String)
        case applicationContext(deviceID: String)
        case selectApplication(deviceID: String, applicationID: String)
        case installApplication(deviceID: String, bundleURL: URL)
        case uninstallApplication(deviceID: String, applicationID: String)
        case launchApplication(
            deviceID: String,
            applicationID: String?,
            options: ApplicationLaunchOptions
        )
        case activateApplication(deviceID: String, applicationID: String?)
        case terminateApplication(deviceID: String, applicationID: String?)
        case resetApplication(deviceID: String, applicationID: String?)
        case openURL(deviceID: String, url: URL)
    }

    private let handlers: Handlers
    private(set) var invocations: [Invocation] = []
    /// The layers the last tree read asked for, beside the lean default.
    private(set) var lastAccessibilityTreeLayers: Set<AccessibilityTreeLayer> = []
    /// Element waits (D7), kept apart from `invocations` so existing expectations stay exact.
    private(set) var elementWaits: [FakeElementWait] = []
    /// Scrolls (J3), kept apart from `invocations` for the same reason.
    private(set) var scrolls: [FakeScroll] = []

    /// The notice `takeDaemonNotice()` hands out once; tests set it to simulate a daemon mismatch.
    nonisolated let pendingDaemonNotice = Mutex<DaemonCoexistence.Notice?>(nil)

    nonisolated func takeDaemonNotice() -> DaemonCoexistence.Notice? {
        pendingDaemonNotice.withLock { notice in
            defer { notice = nil }
            return notice
        }
    }

    nonisolated let deviceSessionID: String?

    init(handlers: Handlers = Handlers(), deviceSessionID: String? = nil) {
        self.deviceSessionID = deviceSessionID
        self.handlers = handlers
    }

    nonisolated func observeDevices() -> AsyncThrowingStream<TrailObserved<DeviceList>, any Error> {
        handlers.observeDevices()
    }

    nonisolated func observeSessions() -> AsyncThrowingStream<TrailObserved<[SessionSnapshot]>, any Error> {
        handlers.observeSessions()
    }

    nonisolated func observeApplicationContext(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<ApplicationContextSnapshot>, any Error> {
        handlers.observeApplicationContext(deviceID)
    }

    nonisolated func observeAppPermissions(
        deviceID: String,
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppPermissionsResult>>, any Error> {
        handlers.observeAppPermissions(deviceID, applicationID)
    }

    nonisolated func observeMicrophone(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<MicrophoneState>, any Error> {
        handlers.observeMicrophone(deviceID)
    }

    nonisolated func observeMicrophonePresets(
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<MicrophonePresetCollection>, any Error> {
        handlers.observeMicrophonePresets(applicationID)
    }

    nonisolated func observeCamera(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<CameraRuntimeHealthResult>>, any Error> {
        handlers.observeCamera(deviceID)
    }

    nonisolated func observeLocationTrip(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<LocationTripStatus>, any Error> {
        handlers.observeLocationTrip(deviceID)
    }

    nonisolated func observeScreenReader(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderStateResult>>, any Error> {
        handlers.observeScreenReader(deviceID)
    }

    nonisolated func observeScreenReaderCursor(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderReadResult>>, any Error> {
        handlers.observeScreenReaderCursor(deviceID)
    }

    nonisolated func observeNetworkCondition(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkConditionState>>, any Error> {
        handlers.observeNetworkCondition(deviceID)
    }

    nonisolated func observeHostCameras(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<HostCameraCatalogResult>>, any Error> {
        handlers.observeHostCameras(deviceID)
    }

    nonisolated func observeScreenGeometry(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenInfo>>, any Error> {
        handlers.observeScreenGeometry(deviceID)
    }

    nonisolated func observeLocation(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<LocationReadbackResult>>, any Error> {
        handlers.observeLocation(deviceID)
    }

    nonisolated func observeLocationPlaces() -> AsyncThrowingStream<TrailObserved<LocationPlacesSnapshot>, any Error> {
        handlers.observeLocationPlaces()
    }

    nonisolated func observeDeepLinks(
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<SavedDeepLinkCollection>, any Error> {
        handlers.observeDeepLinks(applicationID)
    }

    nonisolated func observeAppDataSources(
        deviceID: String,
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataSourceList>>, any Error> {
        handlers.observeAppDataSources(deviceID, applicationID)
    }

    nonisolated func observeAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataContentResult>>, any Error> {
        handlers.observeAppDataContent(deviceID, applicationID, sourceID)
    }

    nonisolated func observeAppDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppDataTableResult>>, any Error> {
        handlers.observeAppDataTable(deviceID, applicationID, sourceID, table)
    }

    nonisolated func observePerception(
        deviceID: String,
        applicationID: String,
        intervalMilliseconds: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerceptionSnapshot>>, any Error> {
        handlers.observePerception(deviceID, applicationID, intervalMilliseconds)
    }

    nonisolated func observeAccessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail,
        applicationID: String?,
        include: Set<AccessibilityTreeLayer>,
        intervalMilliseconds: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilityTreeResult>>, any Error> {
        handlers.observeAccessibilityTree(deviceID, detail, applicationID, include, intervalMilliseconds)
    }

    nonisolated func observeScreenGate(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<ScreenGate>, any Error> {
        handlers.observeScreenGate(deviceID)
    }

    nonisolated func observeFold(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceFoldResult>>, any Error> {
        handlers.observeFold(deviceID)
    }

    nonisolated func observePerformance(
        deviceID: String,
        applicationID: String?,
        processID: Int?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<PerformanceSample>>, any Error> {
        handlers.observePerformance(deviceID, applicationID, processID)
    }

    nonisolated func observeSimulatorServices(
        deviceID: String,
        bundleID: String?
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<TrailSimulatorProfile>>, any Error> {
        handlers.observeSimulatorServices(deviceID, bundleID)
    }

    nonisolated func observeAccessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AccessibilitySettingsResult>>, any Error> {
        handlers.observeAccessibilitySettings(deviceID, mode)
    }

    nonisolated func observeReactNative(
        deviceID: String,
        applicationID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ReactNativeStatus>>, any Error> {
        handlers.observeReactNative(deviceID, applicationID)
    }

    nonisolated func observeNetworkTraffic(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<NetworkTrafficState>>, any Error> {
        handlers.observeNetworkTraffic(deviceID)
    }

    nonisolated func observeBiometricEnrollment(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<BiometricEnrollmentResult>>, any Error> {
        handlers.observeBiometricEnrollment(deviceID)
    }

    nonisolated func observeApplications(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ApplicationList>>, any Error> {
        handlers.observeApplications(deviceID)
    }

    nonisolated func observeRegional(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<RegionalSettingsResult>>, any Error> {
        handlers.observeRegional(deviceID)
    }

    nonisolated func observeRotationLock(
        deviceID: String
    ) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<DeviceRotationLockResult>>, any Error> {
        handlers.observeRotationLock(deviceID)
    }

    nonisolated func observeDevicePairings() -> AsyncThrowingStream<TrailObserved<PhysicalDevicePairingList>, any Error> {
        handlers.observeDevicePairings()
    }

    nonisolated func observeCaptures() -> AsyncThrowingStream<TrailObserved<CaptureListResult>, any Error> {
        handlers.observeCaptures()
    }

    nonisolated func commandLinkReport() throws -> TrailCommandLinkReport {
        try handlers.commandLinkReport()
    }

    nonisolated func changeCommandLink(_ action: TrailCommandLinkAction) throws -> TrailCommandLinkReport {
        try handlers.changeCommandLink(action)
    }

    nonisolated func observeCommandLink() -> AsyncThrowingStream<TrailObserved<CommandLinkState>, any Error> {
        handlers.observeCommandLink()
    }

    func devices() async throws -> DeviceList {
        invocations.append(.devices)
        return try await handlers.devices()
    }

    func sessions() async throws -> SessionList {
        invocations.append(.sessions)
        return try await handlers.sessions()
    }

    func probeSession(deviceID: String) async throws -> SessionProbeResult {
        invocations.append(.probeSession(deviceID: deviceID))
        return try await handlers.probeSession(deviceID)
    }

    func screenInfo(deviceID: String) async throws -> ScreenInfo {
        invocations.append(.screenInfo(deviceID: deviceID))
        return try await handlers.screenInfo(deviceID)
    }

    func captureScreenImage(deviceID: String) async throws -> ScreenCapture {
        invocations.append(.captureScreenImage(deviceID: deviceID))
        return try await handlers.captureScreenImage(deviceID)
    }

    func protectedScreenResult(deviceID: String) async throws -> ProtectedScreenResult {
        invocations.append(.protectedScreen(deviceID: deviceID))
        return try await handlers.protectedScreen(deviceID)
    }

    func capturePerceptionSnapshot(
        deviceID: String,
        applicationID: String?
    ) async throws -> PerceptionSnapshot {
        invocations.append(
            .capturePerceptionSnapshot(deviceID: deviceID, applicationID: applicationID)
        )
        return try await handlers.capturePerceptionSnapshot(deviceID, applicationID)
    }

    func performInput(
        deviceID: String,
        action: InputAction,
        actionID: String?,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool,
        expectScreenReader _: ScreenReaderExpectation?
    ) async throws -> ActionReceipt {
        invocations.append(
            .performInput(
                deviceID: deviceID,
                action: action,
                actionID: actionID,
                completion: completion,
                scrollIntoView: scrollIntoView
            )
        )
        return try await handlers.performInput(deviceID, action, actionID, completion)
    }

    func waitForSynchronization(
        deviceID: String,
        applicationID: String?,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?
    ) async throws -> SynchronizationWaitResult {
        invocations.append(
            .waitForSynchronization(
                deviceID: deviceID,
                applicationID: applicationID,
                policy: policy,
                baseline: baseline,
                visualBaseline: visualBaseline
            )
        )
        return try await handlers.waitForSynchronization(
            deviceID,
            applicationID,
            policy,
            baseline,
            visualBaseline
        )
    }

    func waitForAgentElement(
        deviceID: String,
        applicationID: String?,
        condition: ElementWaitCondition,
        timeoutMilliseconds: UInt64,
        pollIntervalMilliseconds: UInt64
    ) async throws -> SynchronizationWaitResult {
        let wait = FakeElementWait(
            deviceID: deviceID,
            applicationID: applicationID,
            condition: condition,
            timeoutMilliseconds: timeoutMilliseconds,
            pollIntervalMilliseconds: pollIntervalMilliseconds
        )
        elementWaits.append(wait)
        return try await handlers.waitForElement(wait)
    }

    func scrollAgent(
        deviceID: String,
        request: ScrollRequest
    ) async throws -> ScrollResult {
        let scroll = FakeScroll(deviceID: deviceID, request: request)
        scrolls.append(scroll)
        return try await handlers.scroll(scroll)
    }

    func openScreenStreamProbe(
        deviceID: String
    ) async throws -> any TrailMCPScreenStreamHandle {
        invocations.append(.openScreenStreamProbe(deviceID: deviceID))
        return try await handlers.openScreenStreamProbe(deviceID)
    }

    func toolCapabilities(deviceID: String) async throws -> ToolCapabilityReport {
        invocations.append(.toolCapabilities(deviceID: deviceID))
        return try await handlers.toolCapabilities(deviceID)
    }

    func readLogBackfill(
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        limit: Int,
        lookbackSeconds: Int,
        source: LogSource?
    ) async throws -> LogBackfillResult {
        invocations.append(
            .readLogBackfill(
                deviceID: deviceID,
                scope: scope,
                applicationID: applicationID,
                limit: limit,
                lookbackSeconds: lookbackSeconds,
                source: source
            )
        )
        return try await handlers.readLogBackfill(
            deviceID,
            scope,
            applicationID,
            limit,
            lookbackSeconds
        )
    }

    func exportLogArchive(
        deviceID: String,
        lookbackSeconds: Int?,
        destinationDirectory: String
    ) async throws -> LogArchiveExport {
        invocations.append(
            .exportLogArchive(
                deviceID: deviceID,
                lookbackSeconds: lookbackSeconds,
                destinationDirectory: destinationDirectory
            )
        )
        return try await handlers.exportLogArchive(deviceID, lookbackSeconds, destinationDirectory)
    }

    func samplePerformance(
        deviceID: String,
        applicationID: String?,
        processID: Int?
    ) async throws -> PerformanceSample {
        invocations.append(
            .samplePerformance(
                deviceID: deviceID,
                applicationID: applicationID,
                processID: processID
            )
        )
        return try await handlers.samplePerformance(deviceID, applicationID, processID)
    }

    func listAppDataSources(
        deviceID: String,
        applicationID: String
    ) async throws -> AppDataSourceList {
        invocations.append(
            .listAppDataSources(deviceID: deviceID, applicationID: applicationID)
        )
        return try await handlers.listAppDataSources(deviceID, applicationID)
    }

    func readAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String
    ) async throws -> AppDataContentResult {
        invocations.append(
            .readAppDataContent(
                deviceID: deviceID,
                applicationID: applicationID,
                sourceID: sourceID
            )
        )
        return try await handlers.readAppDataContent(deviceID, applicationID, sourceID)
    }

    func readAppDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool
    ) async throws -> AppDataTableResult {
        invocations.append(
            .readAppDataTable(
                deviceID: deviceID,
                applicationID: applicationID,
                sourceID: sourceID,
                table: table,
                offset: offset,
                limit: limit,
                includeInternal: includeInternal
            )
        )
        return try await handlers.readAppDataTable(
            deviceID,
            applicationID,
            sourceID,
            table,
            offset,
            limit,
            includeInternal
        )
    }

    func captureAccessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail,
        applicationID: String?,
        include: Set<AccessibilityTreeLayer>
    ) async throws -> AccessibilityTreeResult {
        lastAccessibilityTreeLayers = include
        invocations.append(.captureAccessibilityTree(
            deviceID: deviceID,
            detail: detail,
            applicationID: applicationID
        ))
        return try await handlers.captureAccessibilityTree(deviceID, detail, applicationID)
    }

    func accessibilityHitTest(
        deviceID: String,
        point: NormalizedPoint
    ) async throws -> AccessibilityHitTestResult {
        invocations.append(.accessibilityHitTest(deviceID: deviceID, point: point))
        return try await handlers.accessibilityHitTest(deviceID, point)
    }

    func accessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode
    ) async throws -> AccessibilitySettingsResult {
        invocations.append(.accessibilitySettings(deviceID: deviceID, mode: mode))
        return try await handlers.accessibilitySettings(deviceID, mode)
    }

    func applyAccessibilitySetting(
        deviceID: String,
        key: AccessibilitySettingKey,
        value: String
    ) async throws -> AccessibilitySettingMutationResult {
        invocations.append(
            .applyAccessibilitySetting(deviceID: deviceID, key: key, value: value)
        )
        return try await handlers.applyAccessibilitySetting(deviceID, key, value)
    }

    func restoreAccessibilitySettings(
        deviceID: String,
        settings: [AccessibilitySettingState]
    ) async throws -> AccessibilitySettingsResult {
        invocations.append(
            .restoreAccessibilitySettings(deviceID: deviceID, settings: settings)
        )
        return try await handlers.restoreAccessibilitySettings(deviceID, settings)
    }

    func restartAccessibilityService(deviceID: String) async throws -> AccessibilityServiceRestartResult {
        invocations.append(.restartAccessibilityService(deviceID: deviceID))
        return try await handlers.restartAccessibilityService(deviceID)
    }

    func setLocation(
        deviceID: String,
        latitude: Double,
        longitude: Double,
        place: LocationPlace?
    ) async throws -> LocationMutationResult {
        invocations.append(
            .setLocation(deviceID: deviceID, latitude: latitude, longitude: longitude, place: place)
        )
        return try await handlers.setLocation(deviceID, latitude, longitude, place)
    }

    func clearLocation(deviceID: String) async throws -> LocationMutationResult {
        invocations.append(.clearLocation(deviceID: deviceID))
        return try await handlers.clearLocation(deviceID)
    }

    func deviceFold(deviceID: String) async throws -> DeviceFoldResult {
        invocations.append(.deviceFold(deviceID: deviceID))
        return try await handlers.deviceFold(deviceID)
    }

    func changeDeviceFold(
        deviceID: String,
        target: DeviceFoldTarget,
        orientation: DevicePhysicalOrientation?,
        sweepMilliseconds: Int?
    ) async throws -> DeviceFoldChangeResult {
        invocations.append(
            .changeDeviceFold(
                deviceID: deviceID,
                target: target,
                sweepMilliseconds: sweepMilliseconds
            )
        )
        return try await handlers.changeDeviceFold(deviceID, target, sweepMilliseconds)
    }

    func changeDeviceOrientation(
        deviceID: String,
        orientation: DevicePhysicalOrientation
    ) async throws -> DeviceOrientationChangeResult {
        invocations.append(.changeDeviceOrientation(deviceID: deviceID, orientation: orientation))
        return try await handlers.changeDeviceOrientation(deviceID, orientation)
    }

    func deviceRotationLock(deviceID: String) async throws -> DeviceRotationLockResult {
        invocations.append(.deviceRotationLock(deviceID: deviceID))
        return try await handlers.deviceRotationLock(deviceID)
    }

    func setDeviceRotationLock(deviceID: String, automatic: Bool) async throws -> DeviceRotationLockResult {
        invocations.append(.setDeviceRotationLock(deviceID: deviceID, automatic: automatic))
        return try await handlers.setDeviceRotationLock(deviceID, automatic)
    }

    func startPhysicalDevicePairing(
        platform _: DevicePlatform,
        method: PhysicalDevicePairingMethod,
        code: String?,
        address: String?
    ) async throws -> PhysicalDevicePairingTicket {
        invocations.append(.startPhysicalDevicePairing(method: method, hasCode: code != nil, address: address))
        return try await handlers.startPhysicalDevicePairing(method, code, address)
    }

    func physicalDevicePairing(id: String) async throws -> PhysicalDevicePairingTicket {
        invocations.append(.physicalDevicePairing(id: id))
        return try await handlers.physicalDevicePairing(id)
    }

    func cancelPhysicalDevicePairing(id: String) async throws -> PhysicalDevicePairing {
        invocations.append(.cancelPhysicalDevicePairing(id: id))
        return try await handlers.cancelPhysicalDevicePairing(id)
    }

    func connectPhysicalDevice(platform _: DevicePlatform, address: String) async throws -> PhysicalDeviceConnectionResult {
        invocations.append(.connectPhysicalDevice(address: address))
        return try await handlers.connectPhysicalDevice(address)
    }

    func disconnectPhysicalDevice(
        platform _: DevicePlatform,
        address: String
    ) async throws -> PhysicalDeviceConnectionResult {
        invocations.append(.disconnectPhysicalDevice(address: address))
        return try await handlers.disconnectPhysicalDevice(address)
    }

    func disconnectDeviceWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult {
        invocations.append(.disconnectDeviceWifi(deviceID: deviceID))
        return try await handlers.disconnectDeviceWifi(deviceID)
    }

    func useDeviceOverWifi(deviceID: String) async throws -> PhysicalDeviceConnectionResult {
        invocations.append(.useDeviceOverWifi(deviceID: deviceID))
        return try await handlers.useDeviceOverWifi(deviceID)
    }

    func forgetDevice(deviceID: String) async throws -> DeviceForgetReceipt {
        invocations.append(.forgetDevice(deviceID: deviceID))
        return try await handlers.forgetDevice(deviceID)
    }

    func deleteDevice(deviceID: String) async throws -> DeviceDeleteReceipt {
        invocations.append(.deleteDevice(deviceID: deviceID))
        return try await handlers.deleteDevice(deviceID)
    }

    func useDevice(deviceID: String) async throws -> DeviceUseReceipt {
        invocations.append(.useDevice(deviceID: deviceID))
        return try await handlers.useDevice(deviceID)
    }

    func releaseDevice(deviceID: String) async throws -> DeviceUseReleaseReceipt {
        invocations.append(.releaseDevice(deviceID: deviceID))
        return try await handlers.releaseDevice(deviceID)
    }

    func deviceControl(deviceID: String) async throws -> DeviceControlState {
        invocations.append(.deviceControl(deviceID: deviceID))
        return try await handlers.deviceControl(deviceID)
    }

    func releaseDeviceControl(deviceID: String) async throws -> DeviceControlReleaseReceipt {
        invocations.append(.releaseDeviceControl(deviceID: deviceID))
        return try await handlers.releaseDeviceControl(deviceID)
    }

    func takeOverDevice(deviceID: String) async throws -> DeviceTakeOverReceipt {
        invocations.append(.takeOverDevice(deviceID: deviceID))
        return try await handlers.takeOverDevice(deviceID)
    }

    func physicalDevicePreferences() async throws -> PhysicalDevicePreferences {
        invocations.append(.physicalDevicePreferences)
        return try await handlers.physicalDevicePreferences()
    }

    func setPhysicalDevicePreferences(_ preferences: PhysicalDevicePreferences) async throws -> PhysicalDevicePreferences {
        invocations.append(.setPhysicalDevicePreferences(preferences))
        return try await handlers.setPhysicalDevicePreferences(preferences)
    }

    func restartADBServer() async throws {
        invocations.append(.restartADBServer)
        try await handlers.restartADBServer()
    }

    func presentDevice(deviceID: String) async throws -> DevicePresentationResult {
        invocations.append(.presentDevice(deviceID: deviceID))
        return try await handlers.presentDevice(deviceID)
    }

    func startCapture(
        deviceID: String,
        kind: CaptureKind,
        applicationID: String?,
        deviceSound: Bool?
    ) async throws -> CaptureResult {
        try await handlers.startCapture(deviceID, kind, applicationID, deviceSound)
    }

    func stopCapture(captureID: String) async throws -> CaptureResult {
        try await handlers.stopCapture(captureID)
    }

    func listCaptures(deviceID: String?, kind: CaptureKind?) async throws -> CaptureListResult {
        try await handlers.listCaptures(deviceID, kind)
    }

    func listCrashes(_ query: CrashListQuery) async throws -> CrashListResult {
        try await handlers.listCrashes(query)
    }

    func readCrash(_ reference: String, detail: CrashDetail, wait: Duration?) async throws -> CrashReadResult {
        try await handlers.readCrash(reference, detail, wait)
    }

    func exportCapture(_ reference: CaptureReference, options: CaptureExportOptions) async throws -> CaptureExportResult {
        try await handlers.exportCapture(reference, options)
    }

    func readCapture(_ reference: CaptureReference) async throws -> CaptureResult {
        try await handlers.readCapture(reference)
    }

    func importCapture(path: String) async throws -> CaptureImportResult {
        try await handlers.importCapture(path)
    }

    func deleteCaptures(captureIDs: [String]) async throws -> CaptureDeleteResult {
        try await handlers.deleteCaptures(captureIDs)
    }

    func listAppPermissions(
        deviceID: String,
        bundleID: String
    ) async throws -> AppPermissionsResult {
        invocations.append(.listAppPermissions(deviceID: deviceID, bundleID: bundleID))
        return try await handlers.listAppPermissions(deviceID, bundleID)
    }

    func setAppPermission(
        deviceID: String,
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus
    ) async throws -> AppPermissionsResult {
        invocations.append(
            .setAppPermission(
                deviceID: deviceID,
                bundleID: bundleID,
                kind: kind,
                status: status
            )
        )
        return try await handlers.setAppPermission(deviceID, bundleID, kind, status)
    }

    func resetAppPermissions(
        deviceID: String,
        bundleID: String
    ) async throws -> AppPermissionsResult {
        invocations.append(.resetAppPermissions(deviceID: deviceID, bundleID: bundleID))
        return try await handlers.resetAppPermissions(deviceID, bundleID)
    }

    func detectBiometricPrompt(deviceID: String) async throws -> BiometricPromptResult {
        invocations.append(.detectBiometricPrompt(deviceID: deviceID))
        return try await handlers.detectBiometricPrompt(deviceID)
    }

    func biometricEnrollment(deviceID: String) async throws -> BiometricEnrollmentResult {
        invocations.append(.biometricEnrollment(deviceID: deviceID))
        return try await handlers.biometricEnrollment(deviceID)
    }

    func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool
    ) async throws -> BiometricEnrollmentResult {
        invocations.append(.setBiometricEnrollment(deviceID: deviceID, enrolled: enrolled))
        return try await handlers.setBiometricEnrollment(deviceID, enrolled)
    }

    func respondToBiometricPrompt(
        deviceID: String,
        outcome: BiometricMatchOutcome
    ) async throws -> BiometricMatchResult {
        invocations.append(.respondToBiometricPrompt(deviceID: deviceID, outcome: outcome))
        return try await handlers.respondToBiometricPrompt(deviceID, outcome)
    }

    func readClipboard(deviceID: String) async throws -> ClipboardReadResult {
        invocations.append(.readClipboard(deviceID: deviceID))
        return try await handlers.readClipboard(deviceID)
    }

    func writeClipboard(
        deviceID: String,
        text: String
    ) async throws -> ClipboardWriteResult {
        invocations.append(.writeClipboard(deviceID: deviceID, text: text))
        return try await handlers.writeClipboard(deviceID, text)
    }

    func configureNetworkProxy(
        deviceID: String,
        configuration: NetworkProxyConfiguration
    ) async throws -> NetworkProxyConfigurationResult {
        invocations.append(
            .configureNetworkProxy(deviceID: deviceID, configuration: configuration)
        )
        return try await handlers.configureNetworkProxy(deviceID, configuration)
    }

    func clearNetworkProxy(deviceID: String) async throws -> NetworkProxyClearResult {
        invocations.append(.clearNetworkProxy(deviceID: deviceID))
        return try await handlers.clearNetworkProxy(deviceID)
    }

    func probeNetworkProxy(
        deviceID: String,
        trafficID: String,
        applicationID: String
    ) async throws -> NetworkProxyProbeResult {
        invocations.append(
            .probeNetworkProxy(
                deviceID: deviceID,
                trafficID: trafficID,
                applicationID: applicationID
            )
        )
        return try await handlers.probeNetworkProxy(deviceID, trafficID, applicationID)
    }

    func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String?,
        relaunch: Bool
    ) async throws -> NetworkTrafficState {
        invocations.append(
            .startNetworkTraffic(
                deviceID: deviceID,
                applicationID: applicationID,
                trafficID: trafficID,
                relaunch: relaunch
            )
        )
        return try await handlers.startNetworkTraffic(deviceID, applicationID, trafficID, relaunch)
    }

    func networkTrafficState(deviceID: String) async throws -> NetworkTrafficState {
        invocations.append(.networkTrafficState(deviceID: deviceID))
        return try await handlers.networkTrafficState(deviceID)
    }

    func reactNativeStatus(deviceID: String, applicationID: String) async throws -> ReactNativeStatus {
        invocations.append(.reactNativeStatus(deviceID: deviceID, applicationID: applicationID))
        return try await handlers.reactNativeStatus(deviceID, applicationID)
    }

    func reconnectReactNative(deviceID: String, applicationID: String) async throws -> ReactNativeStatus {
        invocations.append(.reconnectReactNative(deviceID: deviceID, applicationID: applicationID))
        return try await handlers.reconnectReactNative(deviceID, applicationID)
    }

    func stopNetworkTraffic(deviceID: String) async throws -> NetworkTrafficState {
        invocations.append(.stopNetworkTraffic(deviceID: deviceID))
        return try await handlers.stopNetworkTraffic(deviceID)
    }

    func queryNetworkFlows(
        deviceID: String?,
        trafficID: String,
        operation: NetworkFlowQueryOperation,
        flowID: String?,
        limit: Int,
        filter: NetworkFlowQueryFilter
    ) async throws -> NetworkFlowQueryResult {
        invocations.append(.queryNetworkFlows(
            deviceID: deviceID,
            trafficID: trafficID,
            operation: operation,
            flowID: flowID,
            limit: limit,
            filter: filter
        ))
        return try await handlers.queryNetworkFlows(
            deviceID, trafficID, operation, flowID, limit, filter
        )
    }

    func soundOutput(deviceID: String) async throws -> SoundOutputState {
        invocations.append(.soundOutput(deviceID: deviceID))
        return try await handlers.soundOutput(deviceID)
    }

    func changeSoundOutput(_ change: SoundOutputChange, deviceID: String) async throws -> SoundOutputState {
        invocations.append(.changeSoundOutput(deviceID: deviceID, change: change))
        return try await handlers.changeSoundOutput(deviceID, change)
    }

    func microphone(deviceID: String) async throws -> MicrophoneState {
        invocations.append(.microphone(deviceID: deviceID))
        return try await handlers.microphone(deviceID)
    }

    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws -> MicrophoneState {
        invocations.append(.setMicrophone(deviceID: deviceID, selection: selection))
        return try await handlers.setMicrophone(deviceID, selection)
    }

    func microphonePresets(applicationID: String) async throws -> MicrophonePresetCollection {
        invocations.append(.microphonePresets(applicationID: applicationID))
        return try await handlers.microphonePresets(applicationID)
    }

    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws -> MicrophonePresetCollection {
        invocations.append(.saveMicrophonePreset(preset))
        return try await handlers.saveMicrophonePreset(preset)
    }

    func deleteMicrophonePreset(id: String, applicationID: String) async throws -> MicrophonePresetCollection {
        invocations.append(.deleteMicrophonePreset(id: id, applicationID: applicationID))
        return try await handlers.deleteMicrophonePreset(id, applicationID)
    }

    func describeCamera(deviceID: String) async throws -> CameraDescriptionResult {
        invocations.append(.describeCamera(deviceID: deviceID))
        return try await handlers.describeCamera(deviceID)
    }

    func setCameraSource(
        deviceID: String,
        selection: CameraSourceSelection
    ) async throws -> CameraMutationResult {
        invocations.append(.setCameraSource(deviceID: deviceID, selection: selection))
        return try await handlers.setCameraSource(deviceID, selection)
    }

    func clearCamera(deviceID: String) async throws -> CameraMutationResult {
        invocations.append(.clearCamera(deviceID: deviceID))
        return try await handlers.clearCamera(deviceID)
    }

    func cameraRuntimeHealth(deviceID: String) async throws -> CameraRuntimeHealthResult {
        invocations.append(.cameraRuntimeHealth(deviceID: deviceID))
        return try await handlers.cameraRuntimeHealth(deviceID)
    }

    func restartCameraRuntime(deviceID: String) async throws -> CameraMutationResult {
        invocations.append(.restartCameraRuntime(deviceID: deviceID))
        return try await handlers.restartCameraRuntime(deviceID)
    }

    func releaseCameraRuntime(deviceID: String) async throws -> CameraMutationResult {
        invocations.append(.releaseCameraRuntime(deviceID: deviceID))
        return try await handlers.releaseCameraRuntime(deviceID)
    }

    func confirmCameraActive(
        deviceID: String
    ) async throws -> CameraActivationConfirmationResult {
        invocations.append(.confirmCameraActive(deviceID: deviceID))
        return try await handlers.confirmCameraActive(deviceID)
    }

    func captureCameraPreview(
        deviceID: String,
        maxWidth: Int?,
        format: CameraPreviewFormat
    ) async throws -> CameraPreviewResult {
        invocations.append(
            .captureCameraPreview(deviceID: deviceID, maxWidth: maxWidth, format: format)
        )
        return try await handlers.captureCameraPreview(deviceID, maxWidth, format)
    }

    func readCameraCodes(deviceID: String) async throws -> CameraCodesResult {
        invocations.append(.readCameraCodes(deviceID: deviceID))
        return try await handlers.readCameraCodes(deviceID)
    }

    func hostCameras(deviceID: String) async throws -> HostCameraCatalogResult {
        invocations.append(.hostCameras(deviceID: deviceID))
        return try await handlers.hostCameras(deviceID)
    }

    func readNetworkFlowBody(
        trafficID: String,
        flowID: String,
        direction: NetworkBodyDirection
    ) async throws -> NetworkBodyReadResult {
        invocations.append(
            .readNetworkFlowBody(trafficID: trafficID, flowID: flowID, direction: direction)
        )
        return try await handlers.readNetworkFlowBody(trafficID, flowID, direction)
    }

    func exportNetworkHAR(trafficID: String) async throws -> NetworkHARExportResult {
        invocations.append(.exportNetworkHAR(trafficID: trafficID))
        return try await handlers.exportNetworkHAR(trafficID)
    }

    func networkConditionState(trafficID: String) async throws -> NetworkConditionState {
        invocations.append(.networkConditionState(trafficID: trafficID))
        return try await handlers.networkCondition(trafficID)
    }

    func applyNetworkCondition(
        trafficID: String,
        condition: NetworkCondition
    ) async throws -> NetworkConditionState {
        invocations.append(.applyNetworkCondition(trafficID: trafficID, condition: condition))
        return try await handlers.networkCondition(trafficID)
    }

    func clearNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        invocations.append(.clearNetworkCondition(trafficID: trafficID))
        return try await handlers.networkCondition(trafficID)
    }

    func reconcileNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        invocations.append(.reconcileNetworkCondition(trafficID: trafficID))
        return try await handlers.networkCondition(trafficID)
    }

    func currentLocation(deviceID: String) async throws -> LocationReadbackResult {
        invocations.append(.currentLocation(deviceID: deviceID))
        return try await handlers.currentLocation(deviceID)
    }

    func locationPlaces() async throws -> LocationPlacesSnapshot {
        invocations.append(.locationPlaces)
        return try await handlers.locationPlaces()
    }

    func saveLocationPlace(
        id: UUID?,
        name: String,
        detail: String?,
        coordinates: LocationCoordinates,
        placeID: String?,
        pinned: Bool?
    ) async throws -> LocationPlacesSnapshot {
        invocations.append(
            .saveLocationPlace(
                id: id,
                name: name,
                detail: detail,
                coordinates: coordinates,
                placeID: placeID,
                pinned: pinned
            )
        )
        return try await handlers.locationPlacesMutation()
    }

    func setLocationPlacePinned(id: UUID, pinned: Bool) async throws -> LocationPlacesSnapshot {
        invocations.append(.setLocationPlacePinned(id: id, pinned: pinned))
        return try await handlers.locationPlacesMutation()
    }

    func searchLocationPlaces(
        query: String,
        deviceID: String?,
        limit: Int?
    ) async throws -> LocationSearchResult {
        invocations.append(.searchLocationPlaces(query: query, deviceID: deviceID, limit: limit))
        return try await handlers.locationSearch(query)
    }

    func deleteLocationPlace(id: UUID) async throws -> LocationPlacesSnapshot {
        invocations.append(.deleteLocationPlace(id: id))
        return try await handlers.locationPlacesMutation()
    }

    func startLocationTrip(
        deviceID: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode
    ) async throws -> LocationTripStatus {
        invocations.append(
            .startLocationTrip(deviceID: deviceID, destination: destination, mode: mode)
        )
        return try await handlers.locationTrip(deviceID)
    }

    func locationTrip(deviceID: String) async throws -> LocationTripStatus {
        invocations.append(.locationTrip(deviceID: deviceID))
        return try await handlers.locationTrip(deviceID)
    }

    func controlLocationTrip(
        deviceID: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode?
    ) async throws -> LocationTripStatus {
        invocations.append(
            .controlLocationTrip(deviceID: deviceID, action: action, mode: mode)
        )
        return try await handlers.locationTrip(deviceID)
    }

    func applicationIconImage(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationIconResult {
        invocations.append(.applicationIconImage(deviceID: deviceID, applicationID: applicationID))
        return try await handlers.applicationIconImage(deviceID, applicationID)
    }

    func savedDeepLinks(applicationID: String) async throws -> SavedDeepLinkCollection {
        invocations.append(.savedDeepLinks(applicationID: applicationID))
        return try await handlers.savedDeepLinks(applicationID)
    }

    func saveDeepLink(
        applicationID: String,
        name: String,
        url: URL
    ) async throws -> SavedDeepLinkCollection {
        invocations.append(.saveDeepLink(applicationID: applicationID, name: name, url: url))
        return try await handlers.savedDeepLinks(applicationID)
    }

    func deleteSavedDeepLink(
        applicationID: String,
        linkID: String
    ) async throws -> SavedDeepLinkDeletion {
        invocations.append(.deleteSavedDeepLink(applicationID: applicationID, linkID: linkID))
        return try await handlers.deleteSavedDeepLink(applicationID, linkID)
    }

    func daemonHealth() async throws -> DaemonHealth? {
        invocations.append(.daemonHealth)
        return try await handlers.daemonHealth()
    }

    func hostReadiness() async throws -> HostReadinessReport {
        invocations.append(.hostReadiness)
        return try await handlers.hostReadiness()
    }

    func exportDiagnostics(to destination: URL?, note: String?) async throws -> DiagnosticsExport {
        invocations.append(.exportDiagnostics(destination?.path, note))
        return try await handlers.exportDiagnostics(destination)
    }

    /// Reading the toolsets is not recorded: `list_capabilities` and `list_toolsets` read them as a side
    /// of their own call, and most invocation lists pin only the call under test.
    func toolsets() async throws -> TrailToolsetSettings {
        try await handlers.toolsets()
    }

    func setToolsets(_ enabled: Set<TrailToolset>) async throws -> TrailToolsetSettings {
        invocations.append(.setToolsets(enabled))
        return try await handlers.setToolsets(enabled)
    }

    nonisolated func observeToolsets() -> AsyncThrowingStream<TrailObserved<TrailToolsetSettings>, any Error> {
        handlers.observeToolsets()
    }

    func quitSettings() async throws -> TrailQuitSettings {
        invocations.append(.quitSettings)
        return .default
    }

    func changeQuitSettings(
        keepInMenuBar: Bool?,
        devicesOnQuit: TrailQuitDevicesPolicy?
    ) async throws -> TrailQuitSettings {
        invocations.append(.changeQuitSettings(keepInMenuBar: keepInMenuBar, devicesOnQuit: devicesOnQuit))
        return try await handlers.changeQuitSettings(keepInMenuBar, devicesOnQuit)
    }

    func captureSettings() async throws -> TrailCaptureSettings {
        invocations.append(.captureSettings)
        return .default
    }

    func changeCaptureSettings(
        recordsDeviceSound: Bool?,
        soundReminderSuppressed: Bool?
    ) async throws -> TrailCaptureSettings {
        invocations.append(.changeCaptureSettings(recordsDeviceSound: recordsDeviceSound, soundReminderSuppressed: soundReminderSuppressed))
        return try await handlers.changeCaptureSettings(recordsDeviceSound, soundReminderSuppressed)
    }

    func startDevice(deviceID: String, coldBoot: Bool) async throws -> DeviceStartReceipt {
        invocations.append(.startDevice(deviceID: deviceID, coldBoot: coldBoot))
        return try await handlers.startDevice(deviceID)
    }

    func stopDevice(deviceID: String) async throws -> DeviceStopReceipt {
        invocations.append(.stopDevice(deviceID: deviceID))
        return try await handlers.stopDevice(deviceID)
    }

    func restartDevice(deviceID: String) async throws -> DeviceRestartReceipt {
        invocations.append(.restartDevice(deviceID: deviceID))
        return try await handlers.restartDevice(deviceID)
    }

    func resolveDeviceModel(deviceID: String) async throws -> DeviceModelDescriptor {
        invocations.append(.resolveDeviceModel(deviceID: deviceID))
        return try await handlers.resolveDeviceModel(deviceID)
    }

    func listApplications(deviceID: String) async throws -> ApplicationList {
        invocations.append(.listApplications(deviceID: deviceID))
        return try await handlers.listApplications(deviceID)
    }

    func applicationContext(deviceID: String) async throws -> ApplicationContextSnapshot {
        invocations.append(.applicationContext(deviceID: deviceID))
        return try await handlers.applicationContext(deviceID)
    }

    func selectApplication(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationOperationReceipt {
        invocations.append(.selectApplication(deviceID: deviceID, applicationID: applicationID))
        return try await handlers.applicationOperation(deviceID, .select)
    }

    func installApplication(
        deviceID: String,
        bundleURL: URL
    ) async throws -> ApplicationOperationReceipt {
        invocations.append(.installApplication(deviceID: deviceID, bundleURL: bundleURL))
        return try await handlers.applicationOperation(deviceID, .install)
    }

    func uninstallApplication(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationOperationReceipt {
        invocations.append(.uninstallApplication(deviceID: deviceID, applicationID: applicationID))
        return try await handlers.applicationOperation(deviceID, .uninstall)
    }

    func launchApplication(
        deviceID: String,
        applicationID: String?,
        options: ApplicationLaunchOptions
    ) async throws -> ApplicationOperationReceipt {
        invocations.append(
            .launchApplication(deviceID: deviceID, applicationID: applicationID, options: options)
        )
        return try await handlers.applicationOperation(deviceID, .launch)
    }

    func activateApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt {
        invocations.append(.activateApplication(deviceID: deviceID, applicationID: applicationID))
        return try await handlers.applicationOperation(deviceID, .activate)
    }

    func terminateApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt {
        invocations.append(.terminateApplication(deviceID: deviceID, applicationID: applicationID))
        return try await handlers.applicationOperation(deviceID, .terminate)
    }

    func resetApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt {
        invocations.append(.resetApplication(deviceID: deviceID, applicationID: applicationID))
        return try await handlers.applicationOperation(deviceID, .reset)
    }

    func clearApplicationData(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt {
        try await handlers.applicationOperation(deviceID, .clearData)
    }

    func applicationDetails(
        deviceID: String,
        applicationID: String?,
        includeDataSize: Bool
    ) async throws -> ApplicationDetails {
        throw TrailClientError(code: .internal, message: "Not used by this test.")
    }

    func exportApplication(
        deviceID: String,
        applicationID: String?,
        destination: URL
    ) async throws -> ApplicationExport {
        throw TrailClientError(code: .internal, message: "Not used by this test.")
    }

    func openURL(deviceID: String, url: URL) async throws -> ApplicationOperationReceipt {
        invocations.append(.openURL(deviceID: deviceID, url: url))
        return try await handlers.applicationOperation(deviceID, .openURL)
    }
}

struct FakeScroll: Sendable, Hashable {
    let deviceID: String
    let request: ScrollRequest
}

struct FakeElementWait: Sendable, Hashable {
    let deviceID: String
    let applicationID: String?
    let condition: ElementWaitCondition
    let timeoutMilliseconds: UInt64
    let pollIntervalMilliseconds: UInt64
}
