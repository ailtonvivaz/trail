import Foundation

extension TrailClientWire {
    func applicationContext(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> ApplicationContextSnapshot { throw parityUnavailable() }

    func applicationIcon(
        deviceID _: String,
        applicationID _: String,
        revisionHint _: String?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> ApplicationIconResult { throw parityUnavailable() }

    func applicationDetails(
        deviceID _: String,
        applicationID _: String?,
        includeDataSize _: Bool,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> ApplicationDetails { throw parityUnavailable() }

    func exportApplication(
        deviceID _: String,
        applicationID _: String?,
        destination _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> ApplicationExport { throw parityUnavailable() }

    func sendPush(
        deviceID _: String,
        applicationID _: String,
        payload _: Data,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> SimulatedPushReceipt { throw parityUnavailable() }

    func savedDeepLinks(applicationID _: String) async throws -> SavedDeepLinkCollection {
        throw parityUnavailable()
    }

    func saveDeepLink(
        applicationID _: String,
        name _: String,
        url _: URL
    ) async throws -> SavedDeepLinkCollection { throw parityUnavailable() }

    func deleteSavedDeepLink(
        applicationID _: String,
        linkID _: String
    ) async throws -> SavedDeepLinkDeletion { throw parityUnavailable() }

    func locationPlaces() async throws -> LocationPlacesSnapshot { throw parityUnavailable() }
    func currentLocation(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> LocationReadbackResult { throw parityUnavailable() }
    func upsertLocationPlace(_: SavedLocationPlace) async throws -> LocationPlacesSnapshot {
        throw parityUnavailable()
    }
    func deleteLocationPlace(id _: UUID) async throws -> LocationPlacesSnapshot {
        throw parityUnavailable()
    }
    func setLocationPlacePinned(id _: UUID, pinned _: Bool) async throws -> LocationPlacesSnapshot {
        throw parityUnavailable()
    }
    func searchLocationPlaces(
        deviceID _: String?,
        query _: String,
        limit _: Int?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> LocationSearchResult { throw parityUnavailable() }
    func startLocationTrip(
        deviceID _: String,
        destination _: LocationTripDestination,
        mode _: LocationTravelMode,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> LocationTripStatus { throw parityUnavailable() }
    func locationTrip(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> LocationTripStatus { throw parityUnavailable() }
    func controlLocationTrip(
        deviceID _: String,
        action _: LocationTripControlAction,
        mode _: LocationTravelMode?,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> LocationTripStatus { throw parityUnavailable() }
    func hostCameras(
        deviceID _: String,
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> HostCameraCatalogResult { throw parityUnavailable() }

    func readNetworkBody(
        trafficID _: String,
        reference _: NetworkBodyReference
    ) async throws -> NetworkBodyReadResult { throw parityUnavailable() }
    func exportNetworkHAR(trafficID _: String) async throws -> NetworkHARExportResult {
        throw parityUnavailable()
    }
    func readNetworkEventBackfill(
        trafficID _: String,
        limit _: Int
    ) async throws -> NetworkEventBackfillResult { throw parityUnavailable() }
    func applyNetworkCondition(
        trafficID _: String,
        condition _: NetworkCondition
    ) async throws -> NetworkConditionState { throw parityUnavailable() }
    func networkConditionState(trafficID _: String) async throws -> NetworkConditionState {
        throw parityUnavailable()
    }
    func clearNetworkCondition(trafficID _: String) async throws -> NetworkConditionState {
        throw parityUnavailable()
    }
    func reconcileNetworkCondition(trafficID _: String) async throws -> NetworkConditionState {
        throw parityUnavailable()
    }

    func validateScenario(source _: String, fileName _: String) async throws -> TrailScenarioValidation {
        throw parityUnavailable()
    }
    func startScenarioRun(
        deviceID _: String,
        source _: String,
        fileName _: String,
        environment _: [String: String],
        clientKind _: TrailClientKind,
        clientInstanceID _: String
    ) async throws -> TrailScenarioRunStart { throw parityUnavailable() }
    func readScenarioRun(_: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult { throw parityUnavailable() }
    func cancelScenarioRun(_: TrailScenarioRunSelector) async throws -> TrailScenarioRunResult { throw parityUnavailable() }
    func scenarioSchema() async throws -> Data { throw parityUnavailable() }

    func quitSettings() async throws -> TrailQuitSettings { throw parityUnavailable() }

    func changeQuitSettings(
        keepInMenuBar _: Bool?,
        devicesOnQuit _: TrailQuitDevicesPolicy?
    ) async throws -> TrailQuitSettings { throw parityUnavailable() }

    func captureSettings() async throws -> TrailCaptureSettings { throw parityUnavailable() }

    func changeCaptureSettings(
        recordsDeviceSound _: Bool?,
        soundReminderSuppressed _: Bool?
    ) async throws -> TrailCaptureSettings { throw parityUnavailable() }

    func platformSetup() async throws -> TrailPlatformSetupSnapshot { throw parityUnavailable() }

    func startPlatformSetup(
        platform _: DevicePlatform,
        confirm _: Bool,
        build _: String?,
        model _: String?,
        acceptedLicenses _: [String],
        systemVersion _: String?,
        deviceName _: String?,
        components _: [String]
    ) async throws -> TrailPlatformSetupJob { throw parityUnavailable() }

    func removePlatformComponent(
        platform _: DevicePlatform,
        component _: String,
        confirm _: Bool
    ) async throws -> TrailPlatformSetupJob { throw parityUnavailable() }

    func platformSetupLicense(
        platform _: DevicePlatform,
        id _: String
    ) async throws -> TrailPlatformSetupLicenseText { throw parityUnavailable() }

    func cancelPlatformSetup(platform _: DevicePlatform, component _: String?) async throws -> TrailPlatformSetupJob? {
        throw parityUnavailable()
    }

    func detectPlatformSetup() async throws -> TrailPlatformSetupSnapshot { throw parityUnavailable() }

    func toolsets() async throws -> TrailToolsetSettings { throw parityUnavailable() }

    func setToolsets(_: Set<TrailToolset>) async throws -> TrailToolsetSettings { throw parityUnavailable() }

    private func parityUnavailable() -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "This wire does not implement Trail 1.15 Desktop parity operations."
        )
    }
}
