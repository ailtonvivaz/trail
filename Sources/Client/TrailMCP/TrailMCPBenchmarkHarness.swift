import Foundation
import MCP
import TrailClient

@_spi(Benchmark)
public enum TrailMCPBenchmarkHarness {
    public static let minimumIterations = 10
    public static let maximumIterations = 10_000

    public static func run(iterations: Int) async throws -> Data {
        guard (minimumIterations...maximumIterations).contains(iterations) else {
            throw TrailMCPBenchmarkError.invalidIterations
        }

        var samples = TrailMCPBenchmarkSamples()
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            samples.append(try await runIteration())
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(
            TrailMCPBenchmarkReport(samples: samples, iterations: iterations)
        )
    }
}

private let benchmarkDeviceID = "ios:mcp-benchmark"
private let benchmarkClock = ContinuousClock()

private struct TrailMCPBenchmarkIteration {
    let startupUntilInitialize: UInt64
    let toolsList: UInt64
    let directFakeDevices: UInt64
    let toolsCallTrailDevices: UInt64
    let toolsCallExplicitDevice: UInt64
    let toolsCallAutomaticSelection: UInt64
}

private struct TrailMCPBenchmarkSamples {
    var startupUntilInitialize: [UInt64] = []
    var toolsList: [UInt64] = []
    var directFakeDevices: [UInt64] = []
    var toolsCallTrailDevices: [UInt64] = []
    var toolsCallExplicitDevice: [UInt64] = []
    var toolsCallAutomaticSelection: [UInt64] = []

    mutating func reserveCapacity(_ capacity: Int) {
        startupUntilInitialize.reserveCapacity(capacity)
        toolsList.reserveCapacity(capacity)
        directFakeDevices.reserveCapacity(capacity)
        toolsCallTrailDevices.reserveCapacity(capacity)
        toolsCallExplicitDevice.reserveCapacity(capacity)
        toolsCallAutomaticSelection.reserveCapacity(capacity)
    }

    mutating func append(_ iteration: TrailMCPBenchmarkIteration) {
        startupUntilInitialize.append(iteration.startupUntilInitialize)
        toolsList.append(iteration.toolsList)
        directFakeDevices.append(iteration.directFakeDevices)
        toolsCallTrailDevices.append(iteration.toolsCallTrailDevices)
        toolsCallExplicitDevice.append(iteration.toolsCallExplicitDevice)
        toolsCallAutomaticSelection.append(iteration.toolsCallAutomaticSelection)
    }
}

private struct TrailMCPBenchmarkReport: Encodable {
    let benchmark = "trail_mcp_in_memory"
    let buildConfiguration: String
    let iterations: Int
    let metrics: Metrics
    let schemaVersion = 1
    let unit = "nanoseconds"

    enum CodingKeys: String, CodingKey {
        case benchmark
        case buildConfiguration = "build_configuration"
        case iterations
        case metrics
        case schemaVersion = "schema_version"
        case unit
    }

    init(samples: TrailMCPBenchmarkSamples, iterations: Int) {
        #if DEBUG
            buildConfiguration = "debug"
        #else
            buildConfiguration = "release"
        #endif
        self.iterations = iterations
        metrics = Metrics(samples: samples)
    }

    struct Metrics: Encodable {
        let directFakeDevices: Percentiles
        let startupUntilInitialize: Percentiles
        let toolsCallAutomaticSelection: Percentiles
        let toolsCallExplicitDevice: Percentiles
        let toolsCallTrailDevices: Percentiles
        let toolsList: Percentiles

        enum CodingKeys: String, CodingKey {
            case directFakeDevices = "direct_fake_devices"
            case startupUntilInitialize = "startup_until_initialize"
            case toolsCallAutomaticSelection = "tools_call_automatic_selection"
            case toolsCallExplicitDevice = "tools_call_explicit_device"
            case toolsCallTrailDevices = "tools_call_trail_devices"
            case toolsList = "tools_list"
        }

        init(samples: TrailMCPBenchmarkSamples) {
            directFakeDevices = Percentiles(samples.directFakeDevices)
            startupUntilInitialize = Percentiles(samples.startupUntilInitialize)
            toolsCallAutomaticSelection = Percentiles(samples.toolsCallAutomaticSelection)
            toolsCallExplicitDevice = Percentiles(samples.toolsCallExplicitDevice)
            toolsCallTrailDevices = Percentiles(samples.toolsCallTrailDevices)
            toolsList = Percentiles(samples.toolsList)
        }
    }
}

private struct Percentiles: Encodable {
    let p50: UInt64
    let p95: UInt64

    init(_ samples: [UInt64]) {
        let sorted = samples.sorted()
        p50 = nearestRank(50, in: sorted)
        p95 = nearestRank(95, in: sorted)
    }
}

private func nearestRank(_ percentile: Int, in sortedSamples: [UInt64]) -> UInt64 {
    precondition(!sortedSamples.isEmpty)
    let rank = max(1, (sortedSamples.count * percentile + 99) / 100)
    return sortedSamples[rank - 1]
}

private func runIteration() async throws -> TrailMCPBenchmarkIteration {
    let fake = BenchmarkTrailMCPClient()
    let startupStart = benchmarkClock.now
    let transports = await InMemoryTransport.createConnectedPair()
    let server = TrailMCPServer(
        client: fake,
        environmentDeviceID: nil,
        version: "benchmark"
    )
    let client = Client(
        name: "trail-mcp-benchmark",
        version: "benchmark",
        configuration: .strict
    )

    do {
        try await server.start(transport: transports.server)
        _ = try await client.connect(transport: transports.client)
        let startupUntilInitialize = elapsedNanoseconds(since: startupStart)

        let (toolsList, listedTools) = try await measureNanoseconds {
            try await client.listTools()
        }
        guard listedTools.tools.count == 22 else {
            throw TrailMCPBenchmarkError.unexpectedToolCount(listedTools.tools.count)
        }

        let (directFakeDevices, directlyListedDevices) = try await measureNanoseconds {
            try await fake.devices()
        }
        guard directlyListedDevices.devices.count == 2 else {
            throw TrailMCPBenchmarkError.unexpectedDeviceCount(directlyListedDevices.devices.count)
        }

        let (toolsCallTrailDevices, listedDevices) = try await measureNanoseconds {
            try await callTool(client, name: "list_devices", arguments: [:])
        }
        try requireSuccessful(listedDevices, toolName: "list_devices")

        let (toolsCallExplicitDevice, explicitProbe) = try await measureNanoseconds {
            try await callTool(
                client,
                name: "probe_session",
                arguments: ["deviceId": .string(benchmarkDeviceID)]
            )
        }
        try requireSuccessful(explicitProbe, toolName: "probe_session(explicit)")

        let (toolsCallAutomaticSelection, automaticProbe) = try await measureNanoseconds {
            try await callTool(client, name: "probe_session", arguments: [:])
        }
        try requireSuccessful(automaticProbe, toolName: "probe_session(automatic)")

        await client.disconnect()
        await server.waitUntilCompleted()
        await server.stop()

        return TrailMCPBenchmarkIteration(
            startupUntilInitialize: startupUntilInitialize,
            toolsList: toolsList,
            directFakeDevices: directFakeDevices,
            toolsCallTrailDevices: toolsCallTrailDevices,
            toolsCallExplicitDevice: toolsCallExplicitDevice,
            toolsCallAutomaticSelection: toolsCallAutomaticSelection
        )
    } catch {
        await client.disconnect()
        await server.waitUntilCompleted()
        await server.stop()
        throw error
    }
}

private func measureNanoseconds<Value>(
    _ operation: () async throws -> Value
) async rethrows -> (UInt64, Value) {
    let start = benchmarkClock.now
    let value = try await operation()
    return (elapsedNanoseconds(since: start), value)
}

private func elapsedNanoseconds(since start: ContinuousClock.Instant) -> UInt64 {
    let components = start.duration(to: benchmarkClock.now).components
    let seconds = UInt64(max(components.seconds, 0))
    let attoseconds = UInt64(max(components.attoseconds, 0))
    return seconds * 1_000_000_000 + attoseconds / 1_000_000_000
}

private func callTool(
    _ client: Client,
    name: String,
    arguments: [String: Value]
) async throws -> CallTool.Result {
    let context: RequestContext<CallTool.Result> = try await client.send(
        CallTool.request(.init(name: name, arguments: arguments))
    )
    return try await context.value
}

private func requireSuccessful(_ result: CallTool.Result, toolName: String) throws {
    guard result.isError == false else {
        throw TrailMCPBenchmarkError.toolFailed(toolName)
    }
}

private actor BenchmarkTrailMCPClient: TrailMCPClient {
    func simulatorProfileCatalog() async throws -> TrailSimulatorProfileCatalog {
        throw TrailClientError(code: .internal, message: "unsupported in this client")
    }

    func simulatorProfile(deviceID _: String?, bundleID _: String?) async throws -> TrailSimulatorProfile {
        throw TrailClientError(code: .internal, message: "unsupported in this client")
    }

    func changeSimulatorProfile(
        _: TrailSimulatorProfileChange,
        deviceID _: String?
    ) async throws -> TrailSimulatorProfile {
        throw TrailClientError(code: .internal, message: "unsupported in this client")
    }

    func measureSimulatorProfile(
        deviceID _: String,
        topCount _: Int
    ) async throws -> TrailSimulatorMeasurement {
        throw TrailClientError(code: .internal, message: "unsupported in this client")
    }

    func devices() async throws -> DeviceList {
        benchmarkDeviceList()
    }

    func toolsets() async throws -> TrailToolsetSettings { .default }

    func setToolsets(_ enabled: Set<TrailToolset>) async throws -> TrailToolsetSettings {
        TrailToolsetSettings(enabled: enabled)
    }

    nonisolated func observeToolsets() -> AsyncThrowingStream<TrailObserved<TrailToolsetSettings>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func sessions() async throws -> SessionList {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func probeSession(deviceID: String) async throws -> SessionProbeResult {
        guard deviceID == benchmarkDeviceID || deviceID == "@started" else {
            throw TrailMCPBenchmarkError.unexpectedDeviceID(deviceID)
        }
        return benchmarkSessionProbe()
    }

    func screenInfo(deviceID: String) async throws -> ScreenInfo {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func captureScreenImage(deviceID: String) async throws -> ScreenCapture {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func protectedScreenResult(deviceID: String) async throws -> ProtectedScreenResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func capturePerceptionSnapshot(
        deviceID: String,
        applicationID: String?
    ) async throws -> PerceptionSnapshot {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func performInput(
        deviceID: String,
        action: InputAction,
        actionID: String?,
        completion: InputCompletionPolicy,
        scrollIntoView: Bool,
        expectScreenReader _: ScreenReaderExpectation?
    ) async throws -> ActionReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func waitForSynchronization(
        deviceID: String,
        applicationID: String?,
        policy: InputCompletionPolicy,
        baseline: ObservationReference?,
        visualBaseline: VisualObservationReference?
    ) async throws -> SynchronizationWaitResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func openScreenStreamProbe(
        deviceID: String
    ) async throws -> any TrailMCPScreenStreamHandle {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func toolCapabilities(deviceID: String) async throws -> ToolCapabilityReport {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func readLogBackfill(
        deviceID: String,
        scope: LogBackfillScope,
        applicationID: String?,
        limit: Int,
        lookbackSeconds: Int,
        source: LogSource?
    ) async throws -> LogBackfillResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func exportLogArchive(
        deviceID: String,
        lookbackSeconds: Int?,
        destinationDirectory: String
    ) async throws -> LogArchiveExport {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func samplePerformance(
        deviceID: String,
        applicationID: String?,
        processID: Int?
    ) async throws -> PerformanceSample {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func listAppDataSources(
        deviceID: String,
        applicationID: String
    ) async throws -> AppDataSourceList {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func readAppDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String
    ) async throws -> AppDataContentResult {
        throw TrailMCPBenchmarkError.unimplemented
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
        throw TrailMCPBenchmarkError.unimplemented
    }

    func captureAccessibilityTree(
        deviceID: String,
        detail: AccessibilityTreeDetail,
        applicationID: String?,
        include: Set<AccessibilityTreeLayer>
    ) async throws -> AccessibilityTreeResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func accessibilityHitTest(
        deviceID: String,
        point: NormalizedPoint
    ) async throws -> AccessibilityHitTestResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func accessibilitySettings(
        deviceID: String,
        mode: AccessibilitySettingsReadMode
    ) async throws -> AccessibilitySettingsResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func applyAccessibilitySetting(
        deviceID: String,
        key: AccessibilitySettingKey,
        value: String
    ) async throws -> AccessibilitySettingMutationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func restoreAccessibilitySettings(
        deviceID: String,
        settings: [AccessibilitySettingState]
    ) async throws -> AccessibilitySettingsResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func restartAccessibilityService(deviceID: String) async throws -> AccessibilityServiceRestartResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func setLocation(
        deviceID: String,
        latitude: Double,
        longitude: Double,
        place: LocationPlace?
    ) async throws -> LocationMutationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func clearLocation(deviceID: String) async throws -> LocationMutationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func deviceFold(deviceID: String) async throws -> DeviceFoldResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func changeDeviceFold(
        deviceID: String,
        target: DeviceFoldTarget,
        orientation: DevicePhysicalOrientation?,
        sweepMilliseconds: Int?
    ) async throws -> DeviceFoldChangeResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func changeDeviceOrientation(
        deviceID: String,
        orientation: DevicePhysicalOrientation
    ) async throws -> DeviceOrientationChangeResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func presentDevice(deviceID: String) async throws -> DevicePresentationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func startCapture(deviceID: String, kind: CaptureKind, applicationID: String?, deviceSound: Bool?) async throws -> CaptureResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func stopCapture(captureID: String) async throws -> CaptureResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func listCaptures(deviceID: String?, kind: CaptureKind?) async throws -> CaptureListResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func listCrashes(_ query: CrashListQuery) async throws -> CrashListResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func readCrash(_ reference: String, detail: CrashDetail, wait: Duration?) async throws -> CrashReadResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func exportCapture(_ reference: CaptureReference, options: CaptureExportOptions) async throws -> CaptureExportResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func readCapture(_ reference: CaptureReference) async throws -> CaptureResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func importCapture(path: String) async throws -> CaptureImportResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func deleteCaptures(captureIDs: [String]) async throws -> CaptureDeleteResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func listAppPermissions(
        deviceID: String,
        bundleID: String
    ) async throws -> AppPermissionsResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func setAppPermission(
        deviceID: String,
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus
    ) async throws -> AppPermissionsResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func resetAppPermissions(
        deviceID: String,
        bundleID: String
    ) async throws -> AppPermissionsResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func detectBiometricPrompt(deviceID: String) async throws -> BiometricPromptResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func biometricEnrollment(deviceID: String) async throws -> BiometricEnrollmentResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool
    ) async throws -> BiometricEnrollmentResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func respondToBiometricPrompt(
        deviceID: String,
        outcome: BiometricMatchOutcome
    ) async throws -> BiometricMatchResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func readClipboard(deviceID: String) async throws -> ClipboardReadResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func writeClipboard(
        deviceID: String,
        text: String
    ) async throws -> ClipboardWriteResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func configureNetworkProxy(
        deviceID: String,
        configuration: NetworkProxyConfiguration
    ) async throws -> NetworkProxyConfigurationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func clearNetworkProxy(deviceID: String) async throws -> NetworkProxyClearResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func probeNetworkProxy(
        deviceID: String,
        trafficID: String,
        applicationID: String
    ) async throws -> NetworkProxyProbeResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String?,
        relaunch: Bool
    ) async throws -> NetworkTrafficState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func networkTrafficState(deviceID: String) async throws -> NetworkTrafficState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func stopNetworkTraffic(deviceID: String) async throws -> NetworkTrafficState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func soundOutput(deviceID _: String) async throws -> SoundOutputState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func changeSoundOutput(_: SoundOutputChange, deviceID _: String) async throws -> SoundOutputState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func microphone(deviceID: String) async throws -> MicrophoneState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws -> MicrophoneState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func describeCamera(deviceID: String) async throws -> CameraDescriptionResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func setCameraSource(
        deviceID: String,
        selection: CameraSourceSelection
    ) async throws -> CameraMutationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func clearCamera(deviceID: String) async throws -> CameraMutationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func cameraRuntimeHealth(deviceID: String) async throws -> CameraRuntimeHealthResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func restartCameraRuntime(deviceID: String) async throws -> CameraMutationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func releaseCameraRuntime(deviceID: String) async throws -> CameraMutationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func confirmCameraActive(
        deviceID: String
    ) async throws -> CameraActivationConfirmationResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func captureCameraPreview(
        deviceID: String,
        maxWidth: Int?,
        format: CameraPreviewFormat
    ) async throws -> CameraPreviewResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func readCameraCodes(deviceID: String) async throws -> CameraCodesResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func hostCameras(deviceID: String) async throws -> HostCameraCatalogResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func readNetworkFlowBody(
        trafficID: String,
        flowID: String,
        direction: NetworkBodyDirection
    ) async throws -> NetworkBodyReadResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func exportNetworkHAR(trafficID: String) async throws -> NetworkHARExportResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func networkConditionState(trafficID: String) async throws -> NetworkConditionState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func applyNetworkCondition(
        trafficID: String,
        condition: NetworkCondition
    ) async throws -> NetworkConditionState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func clearNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func reconcileNetworkCondition(trafficID: String) async throws -> NetworkConditionState {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func currentLocation(deviceID: String) async throws -> LocationReadbackResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func locationPlaces() async throws -> LocationPlacesSnapshot {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func saveLocationPlace(
        id: UUID?,
        name: String,
        detail: String?,
        coordinates: LocationCoordinates,
        placeID: String?,
        pinned: Bool?
    ) async throws -> LocationPlacesSnapshot {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func setLocationPlacePinned(id: UUID, pinned: Bool) async throws -> LocationPlacesSnapshot {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func searchLocationPlaces(
        query: String,
        deviceID: String?,
        limit: Int?
    ) async throws -> LocationSearchResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func deleteLocationPlace(id: UUID) async throws -> LocationPlacesSnapshot {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func startLocationTrip(
        deviceID: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode
    ) async throws -> LocationTripStatus {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func locationTrip(deviceID: String) async throws -> LocationTripStatus {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func controlLocationTrip(
        deviceID: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode?
    ) async throws -> LocationTripStatus {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func microphonePresets(applicationID: String) async throws -> MicrophonePresetCollection {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws -> MicrophonePresetCollection {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func deleteMicrophonePreset(id: String, applicationID: String) async throws -> MicrophonePresetCollection {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func savedDeepLinks(applicationID: String) async throws -> SavedDeepLinkCollection {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func saveDeepLink(
        applicationID: String,
        name: String,
        url: URL
    ) async throws -> SavedDeepLinkCollection {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func deleteSavedDeepLink(
        applicationID: String,
        linkID: String
    ) async throws -> SavedDeepLinkDeletion {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func applicationIconImage(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationIconResult {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func daemonHealth() async throws -> DaemonHealth? {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func hostReadiness() async throws -> HostReadinessReport {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func exportDiagnostics(to destination: URL?, note: String?) async throws -> DiagnosticsExport {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func startDevice(deviceID: String, coldBoot: Bool) async throws -> DeviceStartReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func stopDevice(deviceID: String) async throws -> DeviceStopReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func restartDevice(deviceID: String) async throws -> DeviceRestartReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func resolveDeviceModel(deviceID: String) async throws -> DeviceModelDescriptor {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func listApplications(deviceID: String) async throws -> ApplicationList {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func applicationContext(deviceID: String) async throws -> ApplicationContextSnapshot {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func selectApplication(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationOperationReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func installApplication(
        deviceID: String,
        bundleURL: URL
    ) async throws -> ApplicationOperationReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func uninstallApplication(
        deviceID: String,
        applicationID: String
    ) async throws -> ApplicationOperationReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func launchApplication(
        deviceID: String,
        applicationID: String?,
        options: ApplicationLaunchOptions
    ) async throws -> ApplicationOperationReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func activateApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func terminateApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func resetApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func clearApplicationData(
        deviceID: String,
        applicationID: String?
    ) async throws -> ApplicationOperationReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func applicationDetails(
        deviceID: String,
        applicationID: String?,
        includeDataSize: Bool
    ) async throws -> ApplicationDetails {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func exportApplication(
        deviceID: String,
        applicationID: String?,
        destination: URL
    ) async throws -> ApplicationExport {
        throw TrailMCPBenchmarkError.unimplemented
    }

    func openURL(deviceID: String, url: URL) async throws -> ApplicationOperationReceipt {
        throw TrailMCPBenchmarkError.unimplemented
    }
}

private enum TrailMCPBenchmarkError: Error, LocalizedError {
    case invalidIterations
    case toolFailed(String)
    case unexpectedDeviceCount(Int)
    case unexpectedDeviceID(String)
    case unexpectedToolCount(Int)
    case unimplemented

    var errorDescription: String? {
        switch self {
        case .invalidIterations:
            "Benchmark iterations must be between 10 and 10000."
        case .toolFailed(let tool):
            "Benchmark tool failed: \(tool)"
        case .unexpectedDeviceCount(let count):
            "Benchmark fake returned \(count) devices."
        case .unexpectedDeviceID(let deviceID):
            "Benchmark selected unexpected device: \(deviceID)"
        case .unexpectedToolCount(let count):
            "Benchmark server listed \(count) tools."
        case .unimplemented:
            "The benchmark invoked an unimplemented fake operation."
        }
    }
}

private func benchmarkDeviceList() -> DeviceList {
    DeviceList(
        devices: [
            DeviceDescriptor(
                deviceID: benchmarkDeviceID,
                reference: "11111111",
                platform: .ios,
                environment: .simulator,
                name: "MCP Benchmark iPhone",
                runtime: "iOS Benchmark",
                observedState: .started,
                bootIdentity: "boot-mcp-benchmark",
                sessionReadiness: .ready,
                diagnostic: nil,
                observedMonotonicNanoseconds: 1
            ),
            DeviceDescriptor(
                deviceID: "android:mcp-benchmark-stopped",
                reference: "22222222",
                platform: .android,
                environment: .emulator,
                name: "MCP Benchmark Android",
                runtime: "Android Benchmark",
                observedState: .stopped,
                bootIdentity: nil,
                sessionReadiness: .notProbed,
                diagnostic: nil,
                observedMonotonicNanoseconds: 2
            ),
        ],
        diagnostics: [],
        metadata: benchmarkMetadata()
    )
}

private func benchmarkSessionProbe() -> SessionProbeResult {
    SessionProbeResult(
        session: SessionSnapshot(
            deviceID: benchmarkDeviceID,
            sessionID: "session-mcp-benchmark",
            daemonBootID: "daemon-mcp-benchmark",
            generation: 1,
            bootIdentity: "boot-mcp-benchmark",
            state: .ready,
            readiness: .ready,
            owners: [],
            claims: [],
            refcount: 0,
            health: .healthy,
            createdMonotonicNanoseconds: 1,
            idleSinceMonotonicNanoseconds: 2,
            lastFailure: nil,
            staleReleaseCount: 0
        ),
        released: true,
        roundTripMilliseconds: 0,
        metadata: benchmarkMetadata()
    )
}

private func benchmarkMetadata() -> ResponseMetadata {
    ResponseMetadata(
        protocolVersion: .current,
        correlationID: "correlation-mcp-benchmark"
    )
}
