import Foundation
import MCP
import TrailClient

/// `wait_for_state_change`: waits on the daemon's observation channel for a change the agent did
/// not cause (the device catalog, the Sessions, one device's application context, one app's
/// permissions, one device's Camera state, Location trip, screen reader state or screen
/// reader cursor). Waits that follow
/// an action stay `wait_for_screen_change, wait_for_settled or wait_for_element`; crashes have their own tools.
enum WaitForChangeTool {
    static let name = "wait_for_state_change"
    static let defaultTimeoutMilliseconds: UInt64 = 10_000

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> [TrailMCPToolDefinition] {
        [
            TrailMCPToolDefinition(
                tool: Tool(
                    name: name,
                    title: "Wait for a state change",
                    description: "Waits for a change the agent did not cause in one state topic. Topics: devices (the device catalog), sessions (the Runtime Sessions), applicationContext (one device's focused application; deviceId) or permissions (one app's permissions; deviceId and applicationId, value {state: available, data} or {state: unavailable, error}), camera (one device's Camera replacement state as get_camera health reports it; deviceId, value {state: available, data} or {state: unavailable, error}), microphone (source and activity from get_microphone, deviceId), soundOutput (where the device plays on the Mac, deviceId), locationTrip (one device's Location trip, as get_location trip reports it; deviceId), locationTripPath (the road of that trip, once per trip: its pathRevision, point count, first and last point and destination, not every point; deviceId), deviceDrivers (who uses one device: every CLI, MCP server or Trail Desktop holding it, each until 15 s after it lets go, this server included; deviceId), screenReader (one device's screen reader on/off and which reader, as get_screen_reader status reports it; deviceId, value {state: available, data} or {state: unavailable, error}) or screenReaderCursor (the element under the screen reader's cursor, as get_screen_reader read cursor reports it; deviceId, unavailable while the reader is off; it changes when the reader speaks, so a touch on the device shows here) or networkCondition (the network condition of one device's current traffic, as get_network_condition reports it; deviceId, unavailable without a traffic that can be shaped) or hostCameras (the Mac cameras one device's Camera can use, as get_camera host_cameras reports them; deviceId) or screenGeometry (one device's screen geometry as get_screen reports it, on every turn or fold; deviceId), location (one device's simulated location, as get_location reports it; deviceId; on the iOS Simulator a location set outside Trail cannot be read back), locationPlaces (the saved places; no deviceId), microphonePresets (saved inputs for an applicationId, no deviceId), deepLinks (one app's saved Deep Links; applicationId, no deviceId) or appDataSources / appDataContent / appDataTable (one app's App Data as get_app_data reads it, read again when the app's data changes; deviceId and applicationId, plus sourceId for content and table and table for table, first page). Also, as the matching tool reports them (deviceId; value is a reading): perception (applicationId, intervalMs), accessibilityTree (detail, include, optional applicationId, intervalMs), screenGate (protected screen, device lock and biometric prompt, three readings), fold, performance (optional applicationId or processId), simulatorServices (optional applicationId), accessibilitySettings (mode), reactNative (applicationId), networkTraffic, biometricEnrollment, applications, regional, rotationLock (the auto-rotate setting of a physical Android device, as get_rotation_lock reports it); captures (the Capture gallery, no deviceId); commandLink (where the terminal `trail` command link points, as trail cli status reports it without the PATH fields: state absent, points_here, points_to_another_trail or not_trails, target, targetExists, targetVersion, channel; no deviceId; installing or removing the link stays a user action: trail cli install or Trail Desktop Settings). Without sinceRevision it returns the current value and its revision at once. With sinceRevision (from a previous call) it waits until a different revision arrives and returns {changed: true, revision, value}, or {changed: false, revision} on timeout. Revisions are only comparable within one daemon run: a revision lower than sinceRevision means the daemon restarted and the value was re-read. After an action use wait_for_screen_change, wait_for_settled or wait_for_element instead; crashes are not a state topic: use list_crashes.",
                    inputSchema: WaitForChangeSchema.input,
                    annotations: .init(
                        readOnlyHint: true,
                        destructiveHint: false,
                        idempotentHint: false,
                        openWorldHint: false
                    ),
                    outputSchema: WaitForChangeSchema.output
                ),
                handler: { arguments in
                    let decoded = try decode(arguments)
                    if decoded.topic != .appDataContent, decoded.topic != .appDataTable {
                        try decoded.requireNoSource()
                    }
                    if decoded.topic != .appDataTable { try decoded.requireNoTable() }
                    try decoded.requireReadOptionsFit()
                    let timeout = try decoded.timeoutMilliseconds()
                    let outcome: WaitForChangeOutput
                    switch decoded.topic {
                    case .devices:
                        try decoded.requireNoDevice()
                        try decoded.requireNoApplication()
                        outcome = try await waitForChange(
                            client.observeDevices(),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .sessions:
                        try decoded.requireNoDevice()
                        try decoded.requireNoApplication()
                        outcome = try await waitForChange(
                            client.observeSessions(),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: { try TrailMCPResult.isoDated(SessionsValue(sessions: $0)) }
                        )
                    case .applicationContext:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForChange(
                            client.observeApplicationContext(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .permissions:
                        let applicationID = try decoded.requireApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeAppPermissions(deviceID: deviceID, applicationID: applicationID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: {
                                try TrailMCPResult.isoDated(ReadingValue(
                                    $0,
                                    fallback: "Trail could not read the app's permissions right now; the next reading may recover."
                                ))
                            }
                        )
                    case .camera:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeCamera(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: {
                                try TrailMCPResult.isoDated(ReadingValue(
                                    $0,
                                    fallback: "Trail could not read the device's Camera state; the next Camera change publishes it."
                                ))
                            }
                        )
                    case .microphone:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForChange(
                            client.observeMicrophone(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .soundOutput:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForChange(
                            client.observeSoundOutput(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .locationTrip:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForChange(
                            client.observeLocationTrip(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .locationTripPath:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeLocationTripPath(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: { try TrailMCPResult.isoDated(LocationTripPathSummary($0)) }
                        )
                    case .screenReader:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeScreenReader(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: {
                                try TrailMCPResult.isoDated(ReadingValue(
                                    $0,
                                    fallback: "Trail could not read the device's screen reader; the next reading may recover."
                                ))
                            }
                        )
                    case .screenReaderCursor:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeScreenReaderCursor(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: {
                                try TrailMCPResult.isoDated(ReadingValue(
                                    $0,
                                    fallback: "Trail could not read the screen reader's cursor; is the reader on?"
                                ))
                            }
                        )
                    case .networkCondition:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeNetworkCondition(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: {
                                try TrailMCPResult.isoDated(ReadingValue(
                                    $0,
                                    fallback: "The device has no network traffic that can be shaped right now."
                                ))
                            }
                        )
                    case .hostCameras:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeHostCameras(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: {
                                try TrailMCPResult.isoDated(ReadingValue(
                                    $0,
                                    fallback: "Trail could not list the Mac cameras for this device right now."
                                ))
                            }
                        )
                    case .screenGeometry:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeScreenGeometry(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: {
                                try TrailMCPResult.isoDated(ReadingValue(
                                    $0,
                                    fallback: "Trail could not read this device's screen geometry right now."
                                ))
                            }
                        )
                    case .location:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeLocation(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: {
                                try TrailMCPResult.isoDated(ReadingValue(
                                    $0,
                                    fallback: "Trail could not read the device's location; set one first."
                                ))
                            }
                        )
                    case .locationPlaces:
                        try decoded.requireNoDevice()
                        try decoded.requireNoApplication()
                        outcome = try await waitForChange(
                            client.observeLocationPlaces(),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .microphonePresets:
                        try decoded.requireNoDevice()
                        let applicationID = try decoded.requireApplication()
                        outcome = try await waitForChange(
                            client.observeMicrophonePresets(applicationID: applicationID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .deepLinks:
                        try decoded.requireNoDevice()
                        let applicationID = try decoded.requireApplication()
                        outcome = try await waitForChange(
                            client.observeDeepLinks(applicationID: applicationID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .appDataSources, .appDataContent, .appDataTable:
                        let applicationID = try decoded.requireApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        let fallback = "Trail could not read the app's data right now; the next reading may recover."
                        switch decoded.topic {
                        case .appDataContent:
                            try decoded.requireNoTable()
                            outcome = try await waitForEncodedChange(
                                client.observeAppDataContent(
                                    deviceID: deviceID,
                                    applicationID: applicationID,
                                    sourceID: try decoded.requireSource()
                                ),
                                since: decoded.sinceRevision,
                                timeoutMilliseconds: timeout,
                                encode: { try TrailMCPResult.isoDated(ReadingValue($0, fallback: fallback)) }
                            )
                        case .appDataTable:
                            outcome = try await waitForEncodedChange(
                                client.observeAppDataTable(
                                    deviceID: deviceID,
                                    applicationID: applicationID,
                                    sourceID: try decoded.requireSource(),
                                    table: try decoded.requireTable()
                                ),
                                since: decoded.sinceRevision,
                                timeoutMilliseconds: timeout,
                                encode: { try TrailMCPResult.isoDated(ReadingValue($0, fallback: fallback)) }
                            )
                        default:
                            try decoded.requireNoSource()
                            try decoded.requireNoTable()
                            outcome = try await waitForEncodedChange(
                                client.observeAppDataSources(deviceID: deviceID, applicationID: applicationID),
                                since: decoded.sinceRevision,
                                timeoutMilliseconds: timeout,
                                encode: { try TrailMCPResult.isoDated(ReadingValue($0, fallback: fallback)) }
                            )
                        }
                    case .deviceDrivers:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForChange(
                            client.observeDeviceDrivers(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .perception:
                        let applicationID = try decoded.requireApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observePerception(
                                deviceID: deviceID,
                                applicationID: applicationID,
                                intervalMilliseconds: decoded.intervalMs
                            ),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the app's screen right now; is it in the foreground?"
                        )
                    case .accessibilityTree:
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeAccessibilityTree(
                                deviceID: deviceID,
                                detail: decoded.detail ?? .standard,
                                applicationID: decoded.applicationID,
                                include: Set(decoded.include ?? []),
                                intervalMilliseconds: decoded.intervalMs
                            ),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the accessibility tree right now."
                        )
                    case .screenGate:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForEncodedChange(
                            client.observeScreenGate(deviceID: deviceID),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout,
                            encode: { try TrailMCPResult.isoDated(ScreenGateValue($0)) }
                        )
                    case .fold:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeFold(deviceID: deviceID),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the device's fold; is it a foldable?"
                        )
                    case .performance:
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observePerformance(
                                deviceID: deviceID,
                                applicationID: decoded.applicationID,
                                processID: decoded.processID
                            ),
                            decoded,
                            timeout,
                            fallback: "Trail could not sample the device's performance right now."
                        )
                    case .simulatorServices:
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeSimulatorServices(deviceID: deviceID, bundleID: decoded.applicationID),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the Simulator's services; is it an iOS Simulator?"
                        )
                    case .accessibilitySettings:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeAccessibilitySettings(deviceID: deviceID, mode: decoded.mode ?? .full),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the device's accessibility settings right now."
                        )
                    case .reactNative:
                        let applicationID = try decoded.requireApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeReactNative(deviceID: deviceID, applicationID: applicationID),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the app's React Native status right now."
                        )
                    case .networkTraffic:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeNetworkTraffic(deviceID: deviceID),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the device's Network capture state right now."
                        )
                    case .biometricEnrollment:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeBiometricEnrollment(deviceID: deviceID),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the device's biometric enrollment right now."
                        )
                    case .applications:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeApplications(deviceID: deviceID),
                            decoded,
                            timeout,
                            fallback: "Trail could not list the device's applications right now."
                        )
                    case .regional:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeRegional(deviceID: deviceID),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the device's regional settings right now."
                        )
                    case .rotationLock:
                        try decoded.requireNoApplication()
                        let deviceID = try client.deviceSelector(
                            explicitDeviceID: decoded.deviceID,
                            environmentDeviceID: environmentDeviceID
                        )
                        outcome = try await waitForReading(
                            client.observeRotationLock(deviceID: deviceID),
                            decoded,
                            timeout,
                            fallback: "Trail could not read the device's rotation lock; only a physical Android device has one."
                        )
                    case .captures:
                        try decoded.requireNoDevice()
                        try decoded.requireNoApplication()
                        outcome = try await waitForChange(
                            client.observeCaptures(),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .commandLink:
                        try decoded.requireNoDevice()
                        try decoded.requireNoApplication()
                        outcome = try await waitForChange(
                            client.observeCommandLink(),
                            since: decoded.sinceRevision,
                            timeoutMilliseconds: timeout
                        )
                    case .crashes:
                        throw TrailMCPArgumentError(
                            message: "crashes is an event topic, not a state topic. Use list_crashes to read the crashes Trail saw."
                        )
                    }
                    let verdict = outcome.changed ? "changed" : "unchanged"
                    return try TrailMCPResult.success(
                        text: "\(decoded.topic.rawValue) \(verdict) at revision \(outcome.revision).",
                        output: outcome
                    )
                }
            )
        ]
    }

    /// Reads `stream` until a revision different from `since` arrives (or, without `since`, until the
    /// first value), or the timeout ends the wait.
    static func waitForChange<Value: Encodable & Sendable>(
        _ stream: AsyncThrowingStream<TrailObserved<Value>, any Error>,
        since: UInt64?,
        timeoutMilliseconds: UInt64,
        encode: @escaping @Sendable (Value) throws -> MCP.Value = { try TrailMCPResult.isoDated($0) }
    ) async throws -> WaitForChangeOutput {
        try await waitForEncodedChange(
            stream,
            since: since,
            timeoutMilliseconds: timeoutMilliseconds,
            encode: encode
        )
    }

    /// `waitForChange` for a reading topic: the value in the daemon's reading shape.
    private static func waitForReading<Result: Encodable & Sendable>(
        _ stream: AsyncThrowingStream<TrailObserved<TrailObservedReading<Result>>, any Error>,
        _ decoded: Arguments,
        _ timeoutMilliseconds: UInt64,
        fallback: String
    ) async throws -> WaitForChangeOutput {
        try await waitForEncodedChange(
            stream,
            since: decoded.sinceRevision,
            timeoutMilliseconds: timeoutMilliseconds,
            encode: { try TrailMCPResult.isoDated(ReadingValue($0, fallback: fallback)) }
        )
    }

    /// `waitForChange` for a value that is not `Encodable` itself (a reading): `encode` says how
    /// it reaches the agent.
    static func waitForEncodedChange<Value: Sendable>(
        _ stream: AsyncThrowingStream<TrailObserved<Value>, any Error>,
        since: UInt64?,
        timeoutMilliseconds: UInt64,
        encode: @escaping @Sendable (Value) throws -> MCP.Value
    ) async throws -> WaitForChangeOutput {
        let current = CurrentRevision(since ?? 0)
        return try await withThrowingTaskGroup(of: WaitForChangeOutput.self) { group in
            group.addTask {
                for try await observed in stream {
                    // Stale, current, dropped, resynchronized and event elements carry no new
                    // state: the client reconnects by itself and the next value is the truth.
                    guard case let .value(value, revision) = observed else { continue }
                    current.set(revision)
                    guard let since else {
                        return WaitForChangeOutput(changed: false, revision: revision, value: try encode(value))
                    }
                    // Different, not greater: revisions restart with the daemon, so a lower one is a
                    // re-read after a restart and counts as a change too.
                    if revision != since {
                        return WaitForChangeOutput(changed: true, revision: revision, value: try encode(value))
                    }
                }
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "The observation ended before a value arrived.",
                    retryable: true
                )
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(timeoutMilliseconds))
                return WaitForChangeOutput(changed: false, revision: current.value, value: nil)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw TrailClientError(code: .internal, message: "The change wait produced no result.")
            }
            return first
        }
    }

    private enum Topic: String, Decodable, Sendable {
        case devices
        case sessions
        case applicationContext
        case permissions
        case camera
        case microphone
        case soundOutput
        case locationTrip
        case locationTripPath
        case deviceDrivers
        case screenReader
        case screenReaderCursor
        case networkCondition
        case hostCameras
        case screenGeometry
        case location
        case locationPlaces
        case deepLinks
        case microphonePresets
        case appDataSources
        case appDataContent
        case appDataTable
        case perception
        case accessibilityTree
        case screenGate
        case fold
        case performance
        case simulatorServices
        case accessibilitySettings
        case reactNative
        case networkTraffic
        case biometricEnrollment
        case captures
        case commandLink
        case applications
        case regional
        case rotationLock
        case crashes
    }

    private struct Arguments: Decodable {
        let topic: Topic
        let deviceID: String?
        let applicationID: String?
        let sourceID: String?
        let table: String?
        let sinceRevision: UInt64?
        let timeoutMs: UInt64?
        let intervalMs: Int?
        let detail: AccessibilityTreeDetail?
        let include: [AccessibilityTreeLayer]?
        let processID: Int?
        let mode: AccessibilitySettingsReadMode?

        private enum CodingKeys: String, CodingKey {
            case topic
            case deviceID = "deviceId"
            case applicationID = "applicationId"
            case sourceID = "sourceId"
            case table
            case sinceRevision
            case timeoutMs
            case intervalMs
            case detail
            case include
            case processID = "processId"
            case mode
        }

        /// intervalMs, detail, include, processId and mode only on the topics that read with them.
        func requireReadOptionsFit() throws {
            if let intervalMs {
                guard topic == .perception || topic == .accessibilityTree else {
                    throw TrailMCPArgumentError(message: "intervalMs only applies to the perception and accessibilityTree topics.")
                }
                guard (250 ... 2_000).contains(intervalMs) else {
                    throw TrailMCPArgumentError(message: "intervalMs must be within 250...2000.")
                }
            }
            if topic != .accessibilityTree, detail != nil || include != nil {
                throw TrailMCPArgumentError(message: "detail and include only apply to the accessibilityTree topic.")
            }
            if let processID {
                guard topic == .performance else {
                    throw TrailMCPArgumentError(message: "processId only applies to the performance topic.")
                }
                guard processID > 0 else {
                    throw TrailMCPArgumentError(message: "processId must be positive.")
                }
            }
            if topic != .accessibilitySettings, mode != nil {
                throw TrailMCPArgumentError(message: "mode only applies to the accessibilitySettings topic.")
            }
        }

        func requireSource() throws -> String {
            guard let sourceID, !sourceID.isEmpty else {
                throw TrailMCPArgumentError(message: "The appDataContent and appDataTable topics require sourceId.")
            }
            return sourceID
        }

        func requireNoSource() throws {
            guard sourceID == nil else {
                throw TrailMCPArgumentError(message: "sourceId only applies to the appDataContent and appDataTable topics.")
            }
        }

        func requireTable() throws -> String {
            guard let table, !table.isEmpty else {
                throw TrailMCPArgumentError(message: "The appDataTable topic requires table.")
            }
            return table
        }

        func requireNoTable() throws {
            guard table == nil else {
                throw TrailMCPArgumentError(message: "table only applies to the appDataTable topic.")
            }
        }

        func requireNoDevice() throws {
            guard deviceID == nil else {
                throw TrailMCPArgumentError(
                    message: "deviceId does not apply to the devices, sessions, locationPlaces, deepLinks, microphonePresets, captures and commandLink topics."
                )
            }
        }

        func requireNoApplication() throws {
            guard applicationID == nil else {
                throw TrailMCPArgumentError(
                    message: "applicationId only applies to the permissions, deepLinks, microphonePresets, App Data, perception, reactNative, accessibilityTree, performance and simulatorServices topics."
                )
            }
        }

        func requireApplication() throws -> String {
            guard let applicationID, !applicationID.isEmpty else {
                throw TrailMCPArgumentError(
                    message: "The permissions, deepLinks, microphonePresets, App Data, perception and reactNative topics require applicationId."
                )
            }
            return applicationID
        }

        /// Bounded like wait_for_screen_change, wait_for_settled or wait_for_element's timeout.
        func timeoutMilliseconds() throws -> UInt64 {
            let timeout = timeoutMs ?? WaitForChangeTool.defaultTimeoutMilliseconds
            guard (1 ... SynchronizationLimits.maximumTimeoutMilliseconds).contains(timeout) else {
                throw TrailMCPArgumentError(
                    message: "timeoutMs must be within 1...\(SynchronizationLimits.maximumTimeoutMilliseconds)."
                )
            }
            return timeout
        }
    }

    private static func decode(_ arguments: [String: MCP.Value]) throws -> Arguments {
        try TrailMCPArgumentDecoder.decode(
            Arguments.self,
            from: arguments,
            allowedKeys: [
                "topic", "deviceId", "applicationId", "sourceId", "table", "sinceRevision", "timeoutMs",
                "intervalMs", "detail", "include", "processId", "mode",
            ]
        )
    }

    private struct SessionsValue: Encodable {
        let sessions: [SessionSnapshot]
    }

    /// The `screenGate` topic's three readings, each in the reading shape.
    private struct ScreenGateValue: Encodable {
        let protectedScreen: ReadingValue<ProtectedScreenResult>
        let deviceLock: ReadingValue<SessionProbeResult>
        let biometricPrompt: ReadingValue<BiometricPromptResult>

        init(_ gate: ScreenGate) {
            protectedScreen = ReadingValue(gate.protectedScreen, fallback: "Trail could not tell whether the screen is protected.")
            deviceLock = ReadingValue(gate.deviceLock, fallback: "Trail could not read the device's lock right now.")
            biometricPrompt = ReadingValue(gate.biometricPrompt, fallback: "Trail could not tell whether a biometric prompt is up.")
        }
    }

    /// A reading in the daemon's own reading shape: `{state: "available", data}` (the same JSON as
    /// the matching tool: list_permissions, get_camera health, get_screen_reader…) or
    /// `{state: "unavailable", error}`, the error with Trail's guidance or `fallback`.
    private struct ReadingValue<Result: Encodable & Sendable>: Encodable {
        let state: String
        let data: Result?
        let error: TrailMCPErrorPayload?

        init(_ reading: TrailObservedReading<Result>, fallback: String) {
            switch reading {
            case let .available(result):
                state = "available"
                data = result
                error = nil
            case let .unavailable(failure):
                state = "unavailable"
                data = nil
                error = TrailMCPErrorPayload(
                    code: failure.code.rawValue,
                    message: TrailMCPResult.agentGuidance(for: failure) ?? fallback,
                    retryable: failure.retryable,
                    causes: failure.causes.map(\.rawValue),
                    details: TrailMCPResult.agentDetails(failure.details)
                )
            }
        }
    }
}

struct WaitForChangeOutput: Codable, Equatable, Sendable {
    let changed: Bool
    let revision: UInt64
    /// The topic's value; absent when the wait timed out.
    let value: MCP.Value?
}

/// The highest revision the wait has seen, for the timeout answer.
private final class CurrentRevision: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: UInt64

    init(_ initial: UInt64) {
        stored = initial
    }

    var value: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ revision: UInt64) {
        lock.lock()
        stored = max(stored, revision)
        lock.unlock()
    }
}

private enum WaitForChangeSchema {
    static let input = TrailMCPSchema.rootObject(
        properties: [
            "topic": TrailMCPSchema.string(
                description: "State topic to watch. crashes is refused: use list_crashes.",
                enum: [
                    "devices", "sessions", "applicationContext", "permissions", "camera", "microphone", "soundOutput", "locationTrip", "locationTripPath", "deviceDrivers",
                    "screenReader", "screenReaderCursor", "networkCondition", "hostCameras", "screenGeometry", "location",
                    "locationPlaces",
                    "deepLinks", "microphonePresets", "appDataSources", "appDataContent", "appDataTable", "perception", "accessibilityTree",
                    "screenGate", "fold", "performance", "simulatorServices", "accessibilitySettings", "reactNative",
                    "networkTraffic", "biometricEnrollment", "captures", "commandLink", "applications", "regional", "rotationLock", "crashes",
                ]
            ),
            "deviceId": TrailMCPSchema.string(
                description: "Device selector for every topic but devices, sessions, locationPlaces, deepLinks, microphonePresets, captures and commandLink: canonical ID, short reference, exact name, or unique platform. Falls back to TRAIL_DEVICE, then automatic selection."
            ),
            "applicationId": TrailMCPSchema.string(
                description: "The app to watch: required by permissions, deepLinks, microphonePresets, App Data, perception and reactNative; optional for accessibilityTree, performance and simulatorServices."
            ),
            "intervalMs": TrailMCPSchema.integer(minimum: 250, maximum: 2_000),
            "detail": TrailMCPSchema.string(
                description: "accessibilityTree only: standard (default) or full.",
                enum: AccessibilityTreeDetail.allCases.map(\.rawValue)
            ),
            "include": TrailMCPSchema.array(
                items: TrailMCPSchema.string(enum: AccessibilityTreeLayer.allCases.map(\.rawValue)),
                description: "accessibilityTree only: layers to keep beside the lean default."
            ),
            "processId": TrailMCPSchema.integer(minimum: 1),
            "mode": TrailMCPSchema.string(
                description: "accessibilitySettings only: fast or full (default).",
                enum: AccessibilitySettingsReadMode.allCases.map(\.rawValue)
            ),
            "sourceId": TrailMCPSchema.string(
                description: "App Data source id (from appDataSources); required by appDataContent and appDataTable."
            ),
            "table": TrailMCPSchema.string(
                description: "App Data table name; required by appDataTable."
            ),
            "sinceRevision": TrailMCPSchema.integer(
                minimum: 0
            ),
            "timeoutMs": TrailMCPSchema.integer(
                minimum: 1,
                maximum: Int(SynchronizationLimits.maximumTimeoutMilliseconds)
            ),
        ],
        required: ["topic"]
    )

    static let output = TrailMCPSchema.rootObject(
        properties: [
            "changed": TrailMCPSchema.boolean(
                description: "True when a revision greater than sinceRevision arrived. False on timeout, and when no sinceRevision was given."
            ),
            "revision": TrailMCPSchema.integer(minimum: 0),
            // The topic's own value (the same JSON as list_devices, list_sessions, get_app
            // context, or a permissions reading around list_permissions's result); left
            // untyped on purpose so it follows those models.
            "value": .object([
                "description": .string("The topic's value at `revision`. Absent on timeout."),
            ]),
        ],
        required: ["changed", "revision"]
    )
}

/// What `locationTripPath` returns to an agent: the road's identity and ends, never its
/// (up to 5000) points.
private struct LocationTripPathSummary: Encodable, Sendable {
    let deviceID: String
    let pathRevision: UInt64
    let pointCount: Int
    let first: LocationCoordinates?
    let last: LocationCoordinates?
    let destination: LocationPlace?

    init(_ path: LocationTripPath) {
        deviceID = path.deviceID
        pathRevision = path.pathRevision
        pointCount = path.points.count
        first = path.points.first
        last = path.points.last
        destination = path.destination
    }

    private enum CodingKeys: String, CodingKey {
        case pathRevision, pointCount, first, last, destination
        case deviceID = "deviceId"
    }
}
