import TrailAPITypes
@testable import TrailClient

/// Existing focused API stubs intentionally implement only the operation under test.
/// T0 adds this default so those stubs remain narrow while dedicated Tool tests provide
/// their own response.
extension APIProtocol {
    func retireDaemon(
        _ input: Operations.RetireDaemon.Input
    ) async throws -> Operations.RetireDaemon.Output {
        throw TrailClientError(
            code: .capabilityUnavailable,
            message: "The test API stub does not implement daemon retirement."
        )
    }

    func getHostReadiness(
        _ input: Operations.GetHostReadiness.Input
    ) async throws -> Operations.GetHostReadiness.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement host readiness."
        )
    }

    func startDevice(
        _ input: Operations.StartDevice.Input
    ) async throws -> Operations.StartDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device start."
        )
    }

    func stopDevice(
        _ input: Operations.StopDevice.Input
    ) async throws -> Operations.StopDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device stop."
        )
    }

    func restartDevice(
        _ input: Operations.RestartDevice.Input
    ) async throws -> Operations.RestartDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device restart."
        )
    }

    func useDevice(
        _ input: Operations.UseDevice.Input
    ) async throws -> Operations.UseDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device use."
        )
    }

    func releaseDevice(
        _ input: Operations.ReleaseDevice.Input
    ) async throws -> Operations.ReleaseDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device use."
        )
    }

    func getPhysicalDevicePreferences(
        _ input: Operations.GetPhysicalDevicePreferences.Input
    ) async throws -> Operations.GetPhysicalDevicePreferences.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement physical device preferences."
        )
    }

    func setPhysicalDevicePreferences(
        _ input: Operations.SetPhysicalDevicePreferences.Input
    ) async throws -> Operations.SetPhysicalDevicePreferences.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement physical device preferences."
        )
    }

    func prepareDevice(
        _ input: Operations.PrepareDevice.Input
    ) async throws -> Operations.PrepareDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device prepare."
        )
    }

    func forgetDevice(
        _ input: Operations.ForgetDevice.Input
    ) async throws -> Operations.ForgetDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device forget."
        )
    }

    func deleteDevice(
        _ input: Operations.DeleteDevice.Input
    ) async throws -> Operations.DeleteDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device delete."
        )
    }

    func takeOverDevice(
        _ input: Operations.TakeOverDevice.Input
    ) async throws -> Operations.TakeOverDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device take over."
        )
    }

    func queryNetworkFlows(
        _ input: Operations.QueryNetworkFlows.Input
    ) async throws -> Operations.QueryNetworkFlows.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Network flow queries."
        )
    }

    func listApplications(
        _ input: Operations.ListApplications.Input
    ) async throws -> Operations.ListApplications.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Application listing."
        )
    }

    func getApplicationContext(
        _ input: Operations.GetApplicationContext.Input
    ) async throws -> Operations.GetApplicationContext.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Application Context.")
    }

    func getApplicationIcon(
        _ input: Operations.GetApplicationIcon.Input
    ) async throws -> Operations.GetApplicationIcon.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Application icon metadata.")
    }

    func getApplicationDetails(
        _ input: Operations.GetApplicationDetails.Input
    ) async throws -> Operations.GetApplicationDetails.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Application details.")
    }

    func exportApplication(
        _ input: Operations.ExportApplication.Input
    ) async throws -> Operations.ExportApplication.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Application export.")
    }

    func readApplicationIconAsset(
        _ input: Operations.ReadApplicationIconAsset.Input
    ) async throws -> Operations.ReadApplicationIconAsset.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Application icon assets.")
    }

    func listSavedDeepLinks(
        _ input: Operations.ListSavedDeepLinks.Input
    ) async throws -> Operations.ListSavedDeepLinks.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement saved Deep Links.")
    }

    func saveDeepLink(
        _ input: Operations.SaveDeepLink.Input
    ) async throws -> Operations.SaveDeepLink.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement saved Deep Link mutation.")
    }

    func deleteSavedDeepLink(
        _ input: Operations.DeleteSavedDeepLink.Input
    ) async throws -> Operations.DeleteSavedDeepLink.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement saved Deep Link deletion.")
    }

    func performNotificationOperation(
        _ input: Operations.PerformNotificationOperation.Input
    ) async throws -> Operations.PerformNotificationOperation.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement notification operations.")
    }

    func performApplicationOperation(
        _ input: Operations.PerformApplicationOperation.Input
    ) async throws -> Operations.PerformApplicationOperation.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Application operations."
        )
    }

    func listToolCapabilities(
        _ input: Operations.ListToolCapabilities.Input
    ) async throws -> Operations.ListToolCapabilities.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Tool capability discovery."
        )
    }

    func readLogBackfill(
        _ input: Operations.ReadLogBackfill.Input
    ) async throws -> Operations.ReadLogBackfill.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement log backfill."
        )
    }

    func samplePerformance(
        _ input: Operations.SamplePerformance.Input
    ) async throws -> Operations.SamplePerformance.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement performance sampling."
        )
    }

    func listAppDataSources(
        _ input: Operations.ListAppDataSources.Input
    ) async throws -> Operations.ListAppDataSources.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement App Data sources.")
    }

    func readAppDataContent(
        _ input: Operations.ReadAppDataContent.Input
    ) async throws -> Operations.ReadAppDataContent.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement App Data content.")
    }

    func readAppDataTable(
        _ input: Operations.ReadAppDataTable.Input
    ) async throws -> Operations.ReadAppDataTable.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement App Data tables.")
    }

    func setLocation(
        _ input: Operations.SetLocation.Input
    ) async throws -> Operations.SetLocation.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Location set."
        )
    }

    func clearLocation(
        _ input: Operations.ClearLocation.Input
    ) async throws -> Operations.ClearLocation.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Location clear."
        )
    }

    func getCurrentLocation(
        _ input: Operations.GetCurrentLocation.Input
    ) async throws -> Operations.GetCurrentLocation.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Location readback.")
    }

    func getLocationPlaces(
        _ input: Operations.GetLocationPlaces.Input
    ) async throws -> Operations.GetLocationPlaces.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement the Location places.")
    }

    func upsertLocationPlace(
        _ input: Operations.UpsertLocationPlace.Input
    ) async throws -> Operations.UpsertLocationPlace.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Location place mutation.")
    }

    func deleteLocationPlace(
        _ input: Operations.DeleteLocationPlace.Input
    ) async throws -> Operations.DeleteLocationPlace.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Location place deletion.")
    }

    func setLocationPlacePinned(
        _ input: Operations.SetLocationPlacePinned.Input
    ) async throws -> Operations.SetLocationPlacePinned.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Location place pins.")
    }

    func searchLocationPlaces(
        _ input: Operations.SearchLocationPlaces.Input
    ) async throws -> Operations.SearchLocationPlaces.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Location search.")
    }

    func startLocationTrip(
        _ input: Operations.StartLocationTrip.Input
    ) async throws -> Operations.StartLocationTrip.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Location trip start.")
    }

    func getLocationTrip(
        _ input: Operations.GetLocationTrip.Input
    ) async throws -> Operations.GetLocationTrip.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Location trip readback.")
    }

    func controlLocationTrip(
        _ input: Operations.ControlLocationTrip.Input
    ) async throws -> Operations.ControlLocationTrip.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Location trip control.")
    }

    func readNetworkBody(
        _ input: Operations.ReadNetworkBody.Input
    ) async throws -> Operations.ReadNetworkBody.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Network body reads.")
    }

    func exportNetworkHAR(
        _ input: Operations.ExportNetworkHAR.Input
    ) async throws -> Operations.ExportNetworkHAR.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Network HAR export.")
    }

    func readNetworkEventBackfill(
        _ input: Operations.ReadNetworkEventBackfill.Input
    ) async throws -> Operations.ReadNetworkEventBackfill.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Network event backfill.")
    }

    func applyNetworkCondition(
        _ input: Operations.ApplyNetworkCondition.Input
    ) async throws -> Operations.ApplyNetworkCondition.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Network conditioning.")
    }

    func getNetworkConditionState(
        _ input: Operations.GetNetworkConditionState.Input
    ) async throws -> Operations.GetNetworkConditionState.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Network condition readback.")
    }

    func clearNetworkCondition(
        _ input: Operations.ClearNetworkCondition.Input
    ) async throws -> Operations.ClearNetworkCondition.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Network condition clear.")
    }

    func reconcileNetworkCondition(
        _ input: Operations.ReconcileNetworkCondition.Input
    ) async throws -> Operations.ReconcileNetworkCondition.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Network condition reconciliation.")
    }

    func listAppPermissions(
        _ input: Operations.ListAppPermissions.Input
    ) async throws -> Operations.ListAppPermissions.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement permission listing."
        )
    }

    func setAppPermission(
        _ input: Operations.SetAppPermission.Input
    ) async throws -> Operations.SetAppPermission.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement permission mutation."
        )
    }

    func resetAppPermissions(
        _ input: Operations.ResetAppPermissions.Input
    ) async throws -> Operations.ResetAppPermissions.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement permission reset."
        )
    }

    func detectBiometricPrompt(
        _ input: Operations.DetectBiometricPrompt.Input
    ) async throws -> Operations.DetectBiometricPrompt.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Biometric prompt is not implemented.")
    }

    func getBiometricEnrollment(
        _ input: Operations.GetBiometricEnrollment.Input
    ) async throws -> Operations.GetBiometricEnrollment.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Biometric enrollment is not implemented.")
    }

    func setBiometricEnrollment(
        _ input: Operations.SetBiometricEnrollment.Input
    ) async throws -> Operations.SetBiometricEnrollment.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Biometric enrollment set is not implemented.")
    }

    func respondToBiometricPrompt(
        _ input: Operations.RespondToBiometricPrompt.Input
    ) async throws -> Operations.RespondToBiometricPrompt.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Biometric response is not implemented.")
    }

    func readClipboard(
        _ input: Operations.ReadClipboard.Input
    ) async throws -> Operations.ReadClipboard.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Clipboard read is not implemented.")
    }

    func writeClipboard(
        _ input: Operations.WriteClipboard.Input
    ) async throws -> Operations.WriteClipboard.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Clipboard write is not implemented.")
    }

    func captureAccessibilityTree(
        _ input: Operations.CaptureAccessibilityTree.Input
    ) async throws -> Operations.CaptureAccessibilityTree.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement accessibility tree capture."
        )
    }

    func accessibilityHitTest(
        _ input: Operations.AccessibilityHitTest.Input
    ) async throws -> Operations.AccessibilityHitTest.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement accessibility hit-test."
        )
    }

    func readAccessibilitySettings(
        _ input: Operations.ReadAccessibilitySettings.Input
    ) async throws -> Operations.ReadAccessibilitySettings.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Settings read is not implemented.")
    }

    func applyAccessibilitySetting(
        _ input: Operations.ApplyAccessibilitySetting.Input
    ) async throws -> Operations.ApplyAccessibilitySetting.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Settings set is not implemented.")
    }

    func restartAccessibilityService(
        _ input: Operations.RestartAccessibilityService.Input
    ) async throws -> Operations.RestartAccessibilityService.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Accessibility service restart is not implemented.")
    }

    func restoreAccessibilitySettings(
        _ input: Operations.RestoreAccessibilitySettings.Input
    ) async throws -> Operations.RestoreAccessibilitySettings.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "Settings restore is not implemented.")
    }

    func configureNetworkProxy(
        _ input: Operations.ConfigureNetworkProxy.Input
    ) async throws -> Operations.ConfigureNetworkProxy.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Network configuration."
        )
    }

    func clearNetworkProxy(
        _ input: Operations.ClearNetworkProxy.Input
    ) async throws -> Operations.ClearNetworkProxy.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Network clear."
        )
    }

    func probeNetworkProxy(
        _ input: Operations.ProbeNetworkProxy.Input
    ) async throws -> Operations.ProbeNetworkProxy.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Network probe."
        )
    }

    func startNetworkTraffic(
        _ input: Operations.StartNetworkTraffic.Input
    ) async throws -> Operations.StartNetworkTraffic.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Network capture start."
        )
    }

    func getReactNativeStatus(
        _ input: Operations.GetReactNativeStatus.Input
    ) async throws -> Operations.GetReactNativeStatus.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement React Native status."
        )
    }

    func reconnectReactNative(
        _ input: Operations.ReconnectReactNative.Input
    ) async throws -> Operations.ReconnectReactNative.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement React Native reconnect."
        )
    }

    func getNetworkTrafficState(
        _ input: Operations.GetNetworkTrafficState.Input
    ) async throws -> Operations.GetNetworkTrafficState.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Network capture state."
        )
    }

    func stopNetworkTraffic(
        _ input: Operations.StopNetworkTraffic.Input
    ) async throws -> Operations.StopNetworkTraffic.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement Network capture stop."
        )
    }

    func listMicrophonePresets(
        _ input: Operations.ListMicrophonePresets.Input
    ) async throws -> Operations.ListMicrophonePresets.Output {
        throw TrailClientError(code: .internal, message: "Unexpected microphone preset list.")
    }

    func saveMicrophonePreset(
        _ input: Operations.SaveMicrophonePreset.Input
    ) async throws -> Operations.SaveMicrophonePreset.Output {
        throw TrailClientError(code: .internal, message: "Unexpected microphone preset save.")
    }

    func deleteMicrophonePreset(
        _ input: Operations.DeleteMicrophonePreset.Input
    ) async throws -> Operations.DeleteMicrophonePreset.Output {
        throw TrailClientError(code: .internal, message: "Unexpected microphone preset deletion.")
    }

    func getSoundOutput(_ input: Operations.GetSoundOutput.Input) async throws -> Operations.GetSoundOutput.Output {
        throw TrailClientError(code: .internal, message: "Unexpected sound output read.")
    }

    func setSoundOutput(_ input: Operations.SetSoundOutput.Input) async throws -> Operations.SetSoundOutput.Output {
        throw TrailClientError(code: .internal, message: "Unexpected sound output change.")
    }

    func getMicrophone(_ input: Operations.GetMicrophone.Input) async throws -> Operations.GetMicrophone.Output {
        throw TrailClientError(code: .internal, message: "Unexpected microphone read.")
    }

    func setMicrophone(_ input: Operations.SetMicrophone.Input) async throws -> Operations.SetMicrophone.Output {
        throw TrailClientError(code: .internal, message: "Unexpected microphone change.")
    }

    func getMicrophoneDriver(
        _ input: Operations.GetMicrophoneDriver.Input
    ) async throws -> Operations.GetMicrophoneDriver.Output {
        throw TrailClientError(code: .internal, message: "Unexpected microphone driver read.")
    }

    func changeMicrophoneDriver(
        _ input: Operations.ChangeMicrophoneDriver.Input
    ) async throws -> Operations.ChangeMicrophoneDriver.Output {
        throw TrailClientError(code: .internal, message: "Unexpected microphone driver change.")
    }

    func describeCamera(
        _ input: Operations.DescribeCamera.Input
    ) async throws -> Operations.DescribeCamera.Output {
        _ = input
        throw unimplementedCameraAPI("describe")
    }

    func listHostCameras(
        _ input: Operations.ListHostCameras.Input
    ) async throws -> Operations.ListHostCameras.Output {
        _ = input
        throw unimplementedCameraAPI("host-cameras")
    }

    func setCameraSource(
        _ input: Operations.SetCameraSource.Input
    ) async throws -> Operations.SetCameraSource.Output {
        _ = input
        throw unimplementedCameraAPI("set")
    }

    func confirmCameraActive(
        _ input: Operations.ConfirmCameraActive.Input
    ) async throws -> Operations.ConfirmCameraActive.Output {
        _ = input
        throw unimplementedCameraAPI("confirm")
    }

    func clearCamera(
        _ input: Operations.ClearCamera.Input
    ) async throws -> Operations.ClearCamera.Output {
        _ = input
        throw unimplementedCameraAPI("clear")
    }

    func getCameraRuntimeHealth(
        _ input: Operations.GetCameraRuntimeHealth.Input
    ) async throws -> Operations.GetCameraRuntimeHealth.Output {
        _ = input
        throw unimplementedCameraAPI("health")
    }

    func restartCameraRuntime(
        _ input: Operations.RestartCameraRuntime.Input
    ) async throws -> Operations.RestartCameraRuntime.Output {
        _ = input
        throw unimplementedCameraAPI("restart")
    }

    func releaseCameraRuntime(
        _ input: Operations.ReleaseCameraRuntime.Input
    ) async throws -> Operations.ReleaseCameraRuntime.Output {
        _ = input
        throw unimplementedCameraAPI("release")
    }

    func captureCameraPreview(
        _ input: Operations.CaptureCameraPreview.Input
    ) async throws -> Operations.CaptureCameraPreview.Output {
        _ = input
        throw unimplementedCameraAPI("preview")
    }

    func readCameraCodes(
        _ input: Operations.ReadCameraCodes.Input
    ) async throws -> Operations.ReadCameraCodes.Output {
        _ = input
        throw unimplementedCameraAPI("codes")
    }
}

private func unimplementedCameraAPI(_ operation: String) -> TrailClientError {
    TrailClientError(
        code: .internal,
        message: "The test API stub does not implement Camera \(operation)."
    )
}

extension TrailClientWire {
    func listAppDataSources(
        deviceID: String,
        applicationID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AppDataSourceList {
        throw TrailClientError(code: .internal, message: "The test wire does not implement App Data sources.")
    }

    func readAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AppDataContentResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement App Data content.")
    }

    func readAppDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        table: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> AppDataTableResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement App Data tables.")
    }
}

extension APIProtocol {
    func presentDevice(
        _ input: Operations.PresentDevice.Input
    ) async throws -> Operations.PresentDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device presentation."
        )
    }

    func getDeviceDrivers(
        _ input: Operations.GetDeviceDrivers.Input
    ) async throws -> Operations.GetDeviceDrivers.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device driver reads."
        )
    }

    func getDeviceControl(
        _ input: Operations.GetDeviceControl.Input
    ) async throws -> Operations.GetDeviceControl.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device control reads."
        )
    }

    func releaseDeviceControl(
        _ input: Operations.ReleaseDeviceControl.Input
    ) async throws -> Operations.ReleaseDeviceControl.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device control release."
        )
    }

    func getProtectedScreen(
        _ input: Operations.GetProtectedScreen.Input
    ) async throws -> Operations.GetProtectedScreen.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement protected screen reads."
        )
    }

    func getDeviceFold(
        _ input: Operations.GetDeviceFold.Input
    ) async throws -> Operations.GetDeviceFold.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device fold reads."
        )
    }

    func changeDeviceFold(
        _ input: Operations.ChangeDeviceFold.Input
    ) async throws -> Operations.ChangeDeviceFold.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device fold changes."
        )
    }

    func getDeviceRotationLock(
        _ input: Operations.GetDeviceRotationLock.Input
    ) async throws -> Operations.GetDeviceRotationLock.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device rotation lock reads."
        )
    }

    func setDeviceRotationLock(
        _ input: Operations.SetDeviceRotationLock.Input
    ) async throws -> Operations.SetDeviceRotationLock.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device rotation lock changes."
        )
    }

    func startPhysicalDevicePairing(
        _ input: Operations.StartPhysicalDevicePairing.Input
    ) async throws -> Operations.StartPhysicalDevicePairing.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement physical device pairing starts."
        )
    }

    func getPhysicalDevicePairing(
        _ input: Operations.GetPhysicalDevicePairing.Input
    ) async throws -> Operations.GetPhysicalDevicePairing.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement physical device pairing reads."
        )
    }

    func cancelPhysicalDevicePairing(
        _ input: Operations.CancelPhysicalDevicePairing.Input
    ) async throws -> Operations.CancelPhysicalDevicePairing.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement physical device pairing cancellations."
        )
    }

    func connectPhysicalDevice(
        _ input: Operations.ConnectPhysicalDevice.Input
    ) async throws -> Operations.ConnectPhysicalDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement physical device connections."
        )
    }

    func disconnectPhysicalDevice(
        _ input: Operations.DisconnectPhysicalDevice.Input
    ) async throws -> Operations.DisconnectPhysicalDevice.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement physical device disconnections."
        )
    }

    func useDeviceOverWifi(
        _ input: Operations.UseDeviceOverWifi.Input
    ) async throws -> Operations.UseDeviceOverWifi.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement use over Wi-Fi."
        )
    }

    func restartADBServer(
        _ input: Operations.RestartADBServer.Input
    ) async throws -> Operations.RestartADBServer.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement the adb server restart."
        )
    }

    func changeDeviceOrientation(
        _ input: Operations.ChangeDeviceOrientation.Input
    ) async throws -> Operations.ChangeDeviceOrientation.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement device orientation changes."
        )
    }

    func startCapture(_ input: Operations.StartCapture.Input) async throws -> Operations.StartCapture.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Captures.")
    }

    func stopCapture(_ input: Operations.StopCapture.Input) async throws -> Operations.StopCapture.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Captures.")
    }

    func listCaptures(_ input: Operations.ListCaptures.Input) async throws -> Operations.ListCaptures.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Captures.")
    }

    func screenReaderState(_ input: Operations.ScreenReaderState.Input) async throws -> Operations.ScreenReaderState.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement the screen reader.")
    }

    func screenReaderCommand(
        _ input: Operations.ScreenReaderCommand.Input
    ) async throws -> Operations.ScreenReaderCommand.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement the screen reader.")
    }

    func screenReaderRead(_ input: Operations.ScreenReaderRead.Input) async throws -> Operations.ScreenReaderRead.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement the screen reader.")
    }

    func listCrashes(_ input: Operations.ListCrashes.Input) async throws -> Operations.ListCrashes.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Crashes.")
    }

    func readCrash(_ input: Operations.ReadCrash.Input) async throws -> Operations.ReadCrash.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Crashes.")
    }

    func exportCrash(_ input: Operations.ExportCrash.Input) async throws -> Operations.ExportCrash.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Crashes.")
    }

    func deleteCrashes(_ input: Operations.DeleteCrashes.Input) async throws -> Operations.DeleteCrashes.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Crashes.")
    }

    func exportCapture(_ input: Operations.ExportCapture.Input) async throws -> Operations.ExportCapture.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Captures.")
    }

    func appendCaptureViews(_ input: Operations.AppendCaptureViews.Input) async throws -> Operations.AppendCaptureViews.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Captures.")
    }

    func deleteCaptures(_ input: Operations.DeleteCaptures.Input) async throws -> Operations.DeleteCaptures.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Captures.")
    }

    func readCapture(_ input: Operations.ReadCapture.Input) async throws -> Operations.ReadCapture.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Captures.")
    }

    func importCapture(_ input: Operations.ImportCapture.Input) async throws -> Operations.ImportCapture.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Captures.")
    }
}

extension TrailClientWire {
    func protectedScreen(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> ProtectedScreenResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement protected screen reads.")
    }

    func deviceFold(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFoldResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement device fold reads.")
    }

    func changeDeviceFold(
        deviceID: String,
        target: DeviceFoldTarget,
        orientation: DevicePhysicalOrientation?,
        sweepMilliseconds: Int?,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceFoldChangeResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement device fold changes.")
    }

    func deviceRotationLock(
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceRotationLockResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement device rotation lock reads.")
    }

    func setDeviceRotationLock(
        deviceID: String,
        automatic: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceRotationLockResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement device rotation lock changes.")
    }

    func changeDeviceOrientation(
        deviceID: String,
        orientation: DevicePhysicalOrientation,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> DeviceOrientationChangeResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement device orientation changes.")
    }

    func startCapture(
        deviceID: String,
        kind: CaptureKind,
        applicationID: String?,
        deviceSound: Bool?,
        fullPage: Bool,
        clientKind: TrailClientKind,
        clientInstanceID: String
    ) async throws -> CaptureResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Captures.")
    }

    func stopCapture(captureID: String) async throws -> CaptureResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Captures.")
    }

    func appendCaptureViews(deviceID: String, views: [CaptureView]) async throws -> Int {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Captures.")
    }

    func listCaptures(deviceID: String?, kind: CaptureKind?) async throws -> CaptureListResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Captures.")
    }

    func exportCapture(_ reference: CaptureReference, options: CaptureExportOptions) async throws -> CaptureExportResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Captures.")
    }

    func readCapture(_ reference: CaptureReference) async throws -> CaptureResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Captures.")
    }

    func importCapture(path: String) async throws -> CaptureImportResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Captures.")
    }

    func deleteCaptures(captureIDs: [String]) async throws -> CaptureDeleteResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Captures.")
    }

    func listCrashes(_ query: CrashListQuery) async throws -> CrashListResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Crashes.")
    }

    func readCrash(_ reference: String, detail: CrashDetail, waitMilliseconds: Int?) async throws -> CrashReadResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Crashes.")
    }

    func exportCrash(_ reference: String, directory: String) async throws -> CrashExportResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Crashes.")
    }

    func deleteCrashes(_ deletion: CrashDeletion) async throws -> CrashDeleteResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement Crashes.")
    }

    func presentDevice(deviceID: String) async throws -> DevicePresentationResult {
        throw TrailClientError(code: .internal, message: "The test wire does not implement device presentation.")
    }
}

extension APIProtocol {
    func getSimulatorProfileCatalog(
        _ input: Operations.GetSimulatorProfileCatalog.Input
    ) async throws -> Operations.GetSimulatorProfileCatalog.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement the Simulator feature catalog."
        )
    }

    func getSimulatorProfile(
        _ input: Operations.GetSimulatorProfile.Input
    ) async throws -> Operations.GetSimulatorProfile.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement reading a Simulator profile."
        )
    }

    func changeSimulatorProfile(
        _ input: Operations.ChangeSimulatorProfile.Input
    ) async throws -> Operations.ChangeSimulatorProfile.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement changing a Simulator profile."
        )
    }

    func measureSimulatorProfile(
        _ input: Operations.MeasureSimulatorProfile.Input
    ) async throws -> Operations.MeasureSimulatorProfile.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement measuring a Simulator."
        )
    }

    func getNetworkSharing(
        _ input: Operations.GetNetworkSharing.Input
    ) async throws -> Operations.GetNetworkSharing.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement network sharing.")
    }

    func changeNetworkSharing(
        _ input: Operations.ChangeNetworkSharing.Input
    ) async throws -> Operations.ChangeNetworkSharing.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement network sharing.")
    }

    func startNetworkSharingInvitation(
        _ input: Operations.StartNetworkSharingInvitation.Input
    ) async throws -> Operations.StartNetworkSharingInvitation.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement network sharing.")
    }

    func endNetworkSharingInvitations(
        _ input: Operations.EndNetworkSharingInvitations.Input
    ) async throws -> Operations.EndNetworkSharingInvitations.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement network sharing.")
    }

    func getRemoteAccess(
        _ input: Operations.GetRemoteAccess.Input
    ) async throws -> Operations.GetRemoteAccess.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement remote access."
        )
    }

    func changeRemoteAccess(
        _ input: Operations.ChangeRemoteAccess.Input
    ) async throws -> Operations.ChangeRemoteAccess.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement remote access."
        )
    }

    func startRemotePairingSession(
        _ input: Operations.StartRemotePairingSession.Input
    ) async throws -> Operations.StartRemotePairingSession.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement remote access."
        )
    }

    func decideRemotePairing(
        _ input: Operations.DecideRemotePairing.Input
    ) async throws -> Operations.DecideRemotePairing.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement remote access."
        )
    }

    func markRemotePairingShown(
        _ input: Operations.MarkRemotePairingShown.Input
    ) async throws -> Operations.MarkRemotePairingShown.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement remote access."
        )
    }

    func revokeRemoteClient(
        _ input: Operations.RevokeRemoteClient.Input
    ) async throws -> Operations.RevokeRemoteClient.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement remote access."
        )
    }

    func submitNearbyPairing(
        _ input: Operations.SubmitNearbyPairing.Input
    ) async throws -> Operations.SubmitNearbyPairing.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement remote access.")
    }

    func updateNearbyPairing(
        _ input: Operations.UpdateNearbyPairing.Input
    ) async throws -> Operations.UpdateNearbyPairing.Output {
        throw TrailClientError(code: .internal, message: "The test API stub does not implement remote access.")
    }

    func resumeNearbyPairing(
        _ input: Operations.ResumeNearbyPairing.Input
    ) async throws -> Operations.ResumeNearbyPairing.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement remote access.")
    }

    func submitRemotePairing(
        _ input: Operations.SubmitRemotePairing.Input
    ) async throws -> Operations.SubmitRemotePairing.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement remote access."
        )
    }

    func readRemotePairing(
        _ input: Operations.ReadRemotePairing.Input
    ) async throws -> Operations.ReadRemotePairing.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement remote access."
        )
    }

    func renewRemoteClientCertificate(
        _ input: Operations.RenewRemoteClientCertificate.Input
    ) async throws -> Operations.RenewRemoteClientCertificate.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement remote access."
        )
    }

    func captureFullPageScreenshot(
        _ input: Operations.CaptureFullPageScreenshot.Input
    ) async throws -> Operations.CaptureFullPageScreenshot.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement full-page screenshots."
        )
    }

    func scrollUntil(
        _ input: Operations.ScrollUntil.Input
    ) async throws -> Operations.ScrollUntil.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement scrolls."
        )
    }

    func readRegionalSettings(
        _ input: Operations.ReadRegionalSettings.Input
    ) async throws -> Operations.ReadRegionalSettings.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement regional settings.")
    }

    func changeRegionalSettings(
        _ input: Operations.ChangeRegionalSettings.Input
    ) async throws -> Operations.ChangeRegionalSettings.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement regional settings.")
    }
}

// Scenario (protocol 1.83): stubs that do not test Scenarios refuse them.
extension APIProtocol {
    func validateScenario(
        _ input: Operations.ValidateScenario.Input
    ) async throws -> Operations.ValidateScenario.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Scenarios.")
    }

    func startScenarioRun(
        _ input: Operations.StartScenarioRun.Input
    ) async throws -> Operations.StartScenarioRun.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Scenarios.")
    }

    func readScenarioRun(
        _ input: Operations.ReadScenarioRun.Input
    ) async throws -> Operations.ReadScenarioRun.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Scenarios.")
    }

    func cancelScenarioRun(
        _ input: Operations.CancelScenarioRun.Input
    ) async throws -> Operations.CancelScenarioRun.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Scenarios.")
    }

    func getScenarioSchema(
        _ input: Operations.GetScenarioSchema.Input
    ) async throws -> Operations.GetScenarioSchema.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement Scenarios.")
    }

    func exportLogArchive(
        _ input: Operations.ExportLogArchive.Input
    ) async throws -> Operations.ExportLogArchive.Output {
        _ = input
        throw TrailClientError(
            code: .internal,
            message: "The test API stub does not implement log archive export."
        )
    }

    func getWebMirror(
        _ input: Operations.GetWebMirror.Input
    ) async throws -> Operations.GetWebMirror.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement the web mirror.")
    }

    func changeWebMirror(
        _ input: Operations.ChangeWebMirror.Input
    ) async throws -> Operations.ChangeWebMirror.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement the web mirror.")
    }

    func getQuitSettings(
        _ input: Operations.GetQuitSettings.Input
    ) async throws -> Operations.GetQuitSettings.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement quit settings.")
    }

    func changeQuitSettings(
        _ input: Operations.ChangeQuitSettings.Input
    ) async throws -> Operations.ChangeQuitSettings.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement quit settings.")
    }

    func getCaptureSettings(
        _ input: Operations.GetCaptureSettings.Input
    ) async throws -> Operations.GetCaptureSettings.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement capture settings.")
    }

    func changeCaptureSettings(
        _ input: Operations.ChangeCaptureSettings.Input
    ) async throws -> Operations.ChangeCaptureSettings.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement capture settings.")
    }

    func getPlatformSetup(
        _ input: Operations.GetPlatformSetup.Input
    ) async throws -> Operations.GetPlatformSetup.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement platform setup.")
    }

    func startPlatformSetup(
        _ input: Operations.StartPlatformSetup.Input
    ) async throws -> Operations.StartPlatformSetup.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement platform setup.")
    }

    func removePlatformComponent(
        _ input: Operations.RemovePlatformComponent.Input
    ) async throws -> Operations.RemovePlatformComponent.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement platform setup.")
    }

    func getPlatformSetupLicense(
        _ input: Operations.GetPlatformSetupLicense.Input
    ) async throws -> Operations.GetPlatformSetupLicense.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement platform setup.")
    }

    func cancelPlatformSetup(
        _ input: Operations.CancelPlatformSetup.Input
    ) async throws -> Operations.CancelPlatformSetup.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement platform setup.")
    }

    func detectPlatformSetup(
        _ input: Operations.DetectPlatformSetup.Input
    ) async throws -> Operations.DetectPlatformSetup.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement platform setup.")
    }

    func getToolsets(
        _ input: Operations.GetToolsets.Input
    ) async throws -> Operations.GetToolsets.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement toolsets.")
    }

    func setToolsets(
        _ input: Operations.SetToolsets.Input
    ) async throws -> Operations.SetToolsets.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement toolsets.")
    }
}

// Action batches and element assertions: stubs that do not test them refuse them.
extension APIProtocol {
    func runActionBatch(
        _ input: Operations.RunActionBatch.Input
    ) async throws -> Operations.RunActionBatch.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement action batches.")
    }

    func readActionBatch(
        _ input: Operations.ReadActionBatch.Input
    ) async throws -> Operations.ReadActionBatch.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement action batches.")
    }

    func cancelActionBatch(
        _ input: Operations.CancelActionBatch.Input
    ) async throws -> Operations.CancelActionBatch.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement action batches.")
    }

    func assertElement(
        _ input: Operations.AssertElement.Input
    ) async throws -> Operations.AssertElement.Output {
        _ = input
        throw TrailClientError(code: .internal, message: "The test API stub does not implement element assertions.")
    }
}
