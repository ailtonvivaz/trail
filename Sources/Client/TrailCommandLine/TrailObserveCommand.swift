import ArgumentParser
import Foundation
import TrailClient

/// `trail observe <topic>`: the daemon's multiplexed observation channel (`GET /v0/observations`),
/// the same one the desktop reads. The client reconnects and resubscribes by itself, so this command
/// never retries: it prints what the stream yields until it is interrupted (or `--once`).
struct ObserveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "observe",
        abstract: "Follow a daemon state or event topic: devices, sessions, applicationContext, permissions, camera, microphone, soundOutput, locationTrip, locationTripPath, deviceDrivers, screenReader, screenReaderCursor, screenReaderSpeech, networkCondition, hostCameras, screenGeometry, location, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, appDataSources, appDataContent, appDataTable, perception, accessibilityTree, screenGate, fold, performance, simulatorServices, accessibilitySettings, reactNative, networkTraffic, biometricEnrollment, captures, deviceArt, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing, commandLink, applications, regional, rotationLock, devicePairings or crashes.",
        discussion: """
        State topics (every topic but crashes and screenReaderSpeech) print the current value first and then \
        one line per change; --once prints that first value and exits. crashes and screenReaderSpeech are event topics: \
        one line per crash created or updated, or per phrase the screen reader says, from now on. \
        Every topic but devices, sessions, crashes, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, captures, deviceArt, devicePairings, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing and commandLink takes --device like the other device commands; \
        permissions also needs --app (the application bundle identifier) and prints a reading: the permissions, or why there are none right now. \
        camera prints a reading of the Camera replacement state (as trail camera health reports it) each time any client changes it; \
        microphone prints the current input source and activity each time they change. \
        soundOutput prints where the device plays on the Mac, why it is silent and its level (as trail sound reports it). \
        locationTrip prints the Location trip at every step; locationTripPath prints the trip's road once per trip (its revision, point count and destination). \
        deviceDrivers prints who uses the device (CLI, MCP, Desktop), each client present until 15 s after its last lease. \
        screenReader prints a reading of the reader's state (as trail screen-reader status reports it) each time it is switched; \
        screenReaderCursor prints a reading of the element under its cursor (unavailable while the reader is off). \
        networkCondition prints a reading of the network condition of the device's current traffic (as trail network condition status reports it). \
        hostCameras prints a reading of the Mac cameras the device's Camera can use (as trail camera host-cameras reports it). \
        screenGeometry prints a reading of the device's screen geometry (as trail screen info reports it) on every turn or fold. \
        location prints a reading of the device's simulated location (as trail location get reports it); locationPlaces prints the saved places. \
        microphonePresets needs --app and prints the number of saved microphone presets for that app. \
        microphoneInputLevel (no --device; optional --input from trail microphone get) prints the live level of one of the Mac's inputs, \
        which stays open while it runs; it never asks for microphone access. \
        microphoneDriver (no --device) prints Trail Microphone's status and the open simulators without sound, as trail microphone driver reports it. \
        deepLinks needs --app and prints that application's saved Deep Links. \
        appDataSources (--app), appDataContent (--app --source) and appDataTable (--app --source --table, first page) print \
        readings of the application's App Data as trail app-data reports it, again whenever the app's data changes. \
        The screen and tool topics print readings of what the matching command reports, again on every change: \
        perception (--app, as trail snapshot) and accessibilityTree (--detail, --include, optional --app, as trail accessibility tree), \
        both with --interval-ms (250 to 2000, the daemon's pause between reads); \
        screenGate (the protected screen, the device lock and the biometric prompt, the three together); \
        fold (as trail fold status); performance (optional --app or --pid, as trail performance sample, about every 1.5 s); \
        simulatorServices (optional --app, as trail simulator services list); accessibilitySettings (--mode fast or full, as trail accessibility settings); \
        reactNative (--app, as trail rn status); networkTraffic (as trail network traffic status); biometricEnrollment (as trail biometrics enrollment); \
        applications (the installed applications), regional (language, region, time zone) and rotationLock (the physical Android auto-rotate setting, as trail rotation status). \
        captures follows the gallery and the latest export (no --device). Use --json for all recent exports. \
        devicePairings prints the Wi-Fi pairing attempts of physical devices (no --device), never the QR code or the pairing code. \
        deviceArt prints the hardware profiles whose shell art Trail downloaded (no --device; a frame shows once its art is there). \
        platformSetup prints what each platform needs and every setup job (no --device; as trail setup) on every change from the Desktop, the CLI or the MCP. \
        hostReadiness prints the Doctor's host readiness (no --device; as trail doctor) on every change of the device catalog, platform setup, the adb local-network evidence or a device frame repair. \
        quitSettings prints what quitting does (no --device; as trail quit-settings) on every change from the Desktop, the CLI or the MCP. \
        toolsets prints the enabled MCP toolsets (no --device; as trail toolsets) on every change from the Desktop, the CLI or the MCP. \
        networkSharing prints this Mac's network for physical devices (no --device; as trail network-sharing) on every change. \
        commandLink prints where the terminal command link points (as trail cli status reports it, without the PATH fields; no --device) on every change in its folder. \
        With --json every message is one NDJSON object (type value, event, dropped, resynchronized, \
        stale or current). A stale line means the connection dropped and is being re-established.
        """
    )

    @Argument(help: "Topic: devices, sessions, applicationContext, permissions, camera, microphone, soundOutput, locationTrip, locationTripPath, deviceDrivers, screenReader, screenReaderCursor, screenReaderSpeech, networkCondition, hostCameras, screenGeometry, location, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, appDataSources, appDataContent, appDataTable, perception, accessibilityTree, screenGate, fold, performance, simulatorServices, accessibilitySettings, reactNative, networkTraffic, biometricEnrollment, captures, deviceArt, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing, commandLink, applications, regional, rotationLock, devicePairings or crashes.")
    var topic: ObserveTopicArgument

    @Option(name: .long, help: TrailCLIHelp.device)
    var device: String?

    @Option(name: .long, help: "Application bundle identifier (permissions, deepLinks, microphonePresets, App Data, perception and reactNative need it; accessibilityTree, performance and simulatorServices take it).")
    var app: String?

    @Option(name: .long, help: "The Mac's input id from trail microphone get (microphoneInputLevel only; its default input without it).")
    var input: String?

    @Option(name: .long, help: "App Data source id (appDataContent and appDataTable only).")
    var source: String?

    @Option(name: .long, help: "App Data table name (appDataTable only).")
    var table: String?

    @Option(name: .long, help: "The daemon's pause between reads in milliseconds, 250 to 2000 (perception and accessibilityTree only; default 250).")
    var intervalMs: Int?

    @Option(name: .long, help: "standard (default) or full (accessibilityTree only).")
    var detail: AccessibilityTreeDetail?

    @Option(
        name: .long,
        parsing: .upToNextOption,
        help: "Layers to keep beside the lean default: keyboard, offscreen, system (accessibilityTree only)."
    )
    var include: [String] = []

    @Option(name: .long, help: "Positive process ID (performance only).")
    var pid: Int?

    @Option(name: .long, help: "fast or full (default) (accessibilitySettings only).")
    var mode: AccessibilitySettingsReadMode?

    @Flag(name: .long, help: "Emit one NDJSON object per message instead of one text line.")
    var json = false

    @Flag(name: .long, help: "Print the current value and exit (state topics only).")
    var once = false

    mutating func run() async throws {
        let topic = self.topic
        let device = self.device
        let app = self.app
        let json = self.json
        let once = self.once
        let source = self.source
        let table = self.table
        let input = self.input
        let options = ObserveReadOptions(
            intervalMs: intervalMs,
            detail: detail,
            include: include,
            pid: pid,
            mode: mode
        )
        try await runCommand(command: "observe", json: json) { environment, output in
            try validateObserveInput(topic: topic, device: device, app: app, once: once)
            try validateAppDataInput(topic: topic, source: source, table: table)
            let layers = try validateReadOptions(topic: topic, options: options)
            switch topic {
            case .devices:
                try await runObserve(
                    stream: environment.observe.devices(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeDevicesLine
                )
            case .sessions:
                try await runObserve(
                    stream: environment.observe.sessions(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveSessionsJSON(sessions: $0)) },
                    describe: observeSessionsLine
                )
            case .applicationContext:
                // Same selection as every device command: --device, TRAIL_DEVICE, else the started
                // device; the daemon resolves the selector on the channel.
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.applicationContext(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeApplicationContextLine
                )
            case .permissions:
                guard let app else {
                    throw TrailClientError(
                        code: .invalidArgument,
                        message: "The permissions topic needs --app <bundle identifier>.",
                        details: [.init(key: "field", value: "app")]
                    )
                }
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.permissions(deviceID, app),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveReadingJSON($0)) },
                    describe: observePermissionsLine
                )
            case .camera:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.camera(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveReadingJSON($0)) },
                    describe: observeCameraLine
                )
            case .microphone:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.microphone(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: { state, mark in
                        observePrefix("microphone", mark) + " device=\(state.deviceID) source=\(state.source)"
                            + " injecting=\(state.injecting) pending=\(state.pending) permission=\(state.permission)"
                            + (state.level.map { " level=\($0)" } ?? "")
                    }
                )
            case .soundOutput:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.soundOutput(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: { state, mark in
                        observePrefix("soundOutput", mark) + " device=\(state.deviceID) output=\(state.output)"
                            + " silence=\(state.silence ?? "none") played=\(state.played)"
                            + (state.level.map { " level=\($0)" } ?? "")
                    }
                )
            case .locationTrip:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.locationTrip(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeLocationTripLine
                )
            case .locationTripPath:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.locationTripPath(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeLocationTripPathLine
                )
            case .deviceDrivers:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.deviceDrivers(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeDeviceDriversLine
                )
            case .screenReader:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.screenReader(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveReadingJSON($0)) },
                    describe: observeScreenReaderLine
                )
            case .screenReaderCursor:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.screenReaderCursor(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveReadingJSON($0)) },
                    describe: observeScreenReaderCursorLine
                )
            case .screenReaderSpeech:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.screenReaderSpeech(deviceID),
                    once: false,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeScreenReaderSpeechLine
                )
            case .networkCondition:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.networkCondition(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveReadingJSON($0)) },
                    describe: observeNetworkConditionLine
                )
            case .hostCameras:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.hostCameras(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveReadingJSON($0)) },
                    describe: observeHostCamerasLine
                )
            case .screenGeometry:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.screenGeometry(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveReadingJSON($0)) },
                    describe: observeScreenGeometryLine
                )
            case .location:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await runObserve(
                    stream: environment.observe.location(deviceID),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveReadingJSON($0)) },
                    describe: observeLocationLine
                )
            case .locationPlaces:
                try await runObserve(
                    stream: environment.observe.locationPlaces(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeLocationPlacesLine
                )
            case .microphonePresets:
                guard let app else {
                    throw TrailClientError(code: .invalidArgument, message: "The microphonePresets topic needs --app.")
                }
                try await runObserve(
                    stream: environment.observe.microphonePresets(app),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: { value, mark in
                        observePrefix("microphonePresets", mark) + " app=\(value.applicationID) count=\(value.presets.count)"
                    }
                )
            case .microphoneInputLevel:
                try await runObserve(
                    stream: environment.observe.microphoneInputLevel(input),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: { value, mark in
                        observePrefix("microphoneInputLevel", mark)
                            + (value.level.map { " level=\($0)" } ?? "")
                            + (value.unavailableReason.map { " unavailable=\($0)" } ?? "")
                    }
                )
            case .microphoneDriver:
                try await runObserve(
                    stream: environment.observe.microphoneDriver(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: { value, mark in
                        observePrefix("microphoneDriver", mark) + " status=\(value.status.rawValue)"
                            + " open=\(value.openSimulators.count) withoutSound=\(value.simulatorsWithoutSound.count)"
                    }
                )
            case .deepLinks:
                guard let app else {
                    throw TrailClientError(
                        code: .invalidArgument,
                        message: "The deepLinks topic needs --app <bundle identifier>.",
                        details: [.init(key: "field", value: "app")]
                    )
                }
                try await runObserve(
                    stream: environment.observe.deepLinks(app),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeDeepLinksLine
                )
            case .appDataSources, .appDataContent, .appDataTable:
                guard let app else {
                    throw TrailClientError(
                        code: .invalidArgument,
                        message: "The \(topic.rawValue) topic needs --app <bundle identifier>.",
                        details: [.init(key: "field", value: "app")]
                    )
                }
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                switch topic {
                case .appDataContent:
                    try await runObserve(
                        stream: environment.observe.appDataContent(deviceID, app, source ?? ""),
                        once: once,
                        json: json,
                        environment: environment,
                        encode: { try observeEncode(ObserveReadingJSON($0)) },
                        describe: observeAppDataContentLine
                    )
                case .appDataTable:
                    try await runObserve(
                        stream: environment.observe.appDataTable(deviceID, app, source ?? "", table ?? ""),
                        once: once,
                        json: json,
                        environment: environment,
                        encode: { try observeEncode(ObserveReadingJSON($0)) },
                        describe: observeAppDataTableLine
                    )
                default:
                    try await runObserve(
                        stream: environment.observe.appDataSources(deviceID, app),
                        once: once,
                        json: json,
                        environment: environment,
                        encode: { try observeEncode(ObserveReadingJSON($0)) },
                        describe: observeAppDataSourcesLine
                    )
                }
            case .perception, .reactNative:
                guard let app else {
                    throw TrailClientError(
                        code: .invalidArgument,
                        message: "The \(topic.rawValue) topic needs --app <bundle identifier>.",
                        details: [.init(key: "field", value: "app")]
                    )
                }
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                if topic == .perception {
                    try await runObserveReading(
                        environment.observe.perception(deviceID, app, options.intervalMs),
                        once: once, json: json, environment: environment, describe: observePerceptionLine
                    )
                } else {
                    try await runObserveReading(
                        environment.observe.reactNative(deviceID, app),
                        once: once, json: json, environment: environment, describe: observeReactNativeLine
                    )
                }
            case .platformSetup:
                try await runObserve(
                    stream: environment.observe.platformSetup(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: { SetupText.observeLine($0, prefix: observePrefix("platformSetup", $1)) }
                )
            case .hostReadiness:
                try await runObserve(
                    stream: environment.observe.hostReadiness(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeHostReadinessLine
                )
            case .quitSettings:
                try await runObserve(
                    stream: environment.observe.quitSettings(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeQuitSettingsLine
                )
            case .toolsets:
                try await runObserve(
                    stream: environment.observe.toolsets(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeToolsetsLine
                )
            case .networkSharing:
                try await runObserve(
                    stream: environment.observe.networkSharing(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeNetworkSharingLine
                )
            case .deviceArt:
                try await runObserve(
                    stream: environment.observe.deviceArt(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeDeviceArtLine
                )
            case .devicePairings:
                try await runObserve(
                    stream: environment.observe.devicePairings(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeDevicePairingsLine
                )
            case .commandLink:
                try await runObserve(
                    stream: environment.observe.commandLink(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeCommandLinkLine
                )
            case .captures:
                try await runObserve(
                    stream: environment.observe.captures(),
                    once: once,
                    json: json,
                    environment: environment,
                    encode: observeEncode,
                    describe: observeCapturesLine
                )
            case .accessibilityTree, .screenGate, .fold, .performance, .simulatorServices, .accessibilitySettings,
                 .networkTraffic, .biometricEnrollment, .applications, .regional, .rotationLock:
                let deviceID = try await selectDevice(
                    explicitDeviceID: device,
                    environment: environment,
                    output: output
                ).deviceID
                try await observeDeviceReading(
                    topic: topic,
                    deviceID: deviceID,
                    app: app,
                    options: options,
                    layers: layers,
                    once: once,
                    json: json,
                    environment: environment
                )
            case .crashes:
                try await runObserve(
                    stream: environment.observe.crashes(),
                    once: false,
                    json: json,
                    environment: environment,
                    encode: { try observeEncode(ObserveCrashJSON(change: $0.kind.rawValue, crash: $0.crash)) },
                    describe: observeCrashLine
                )
            }
        }
    }
}

enum ObserveTopicArgument: String, ExpressibleByArgument, CaseIterable {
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
    case screenReaderSpeech
    case networkCondition
    case hostCameras
    case screenGeometry
    case location
    case locationPlaces
    case deepLinks
    case microphonePresets
    case microphoneInputLevel
    case microphoneDriver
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
    case deviceArt
    case quitSettings
    case platformSetup
    case hostReadiness
    case toolsets
    case networkSharing
    case commandLink
    case applications
    case regional
    case rotationLock
    case devicePairings
    case crashes
}

private func validateObserveInput(
    topic: ObserveTopicArgument,
    device: String?,
    app: String?,
    once: Bool
) throws {
    let globalTopics: Set<ObserveTopicArgument> = [
        .devices, .sessions, .crashes, .locationPlaces, .deepLinks, .microphonePresets, .microphoneInputLevel, .microphoneDriver, .captures, .deviceArt, .devicePairings, .quitSettings, .platformSetup, .hostReadiness, .toolsets, .networkSharing, .commandLink,
    ]
    if globalTopics.contains(topic), device != nil {
        throw TrailClientError(
            code: .invalidArgument,
            message: "--device does not apply to the devices, sessions, crashes, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, captures, deviceArt, devicePairings, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing and commandLink topics.",
            details: [.init(key: "field", value: "device")]
        )
    }
    let appTopics: Set<ObserveTopicArgument> = [
        .permissions, .deepLinks, .microphonePresets, .appDataSources, .appDataContent, .appDataTable, .perception, .reactNative,
    ]
    let optionalAppTopics: Set<ObserveTopicArgument> = [.accessibilityTree, .performance, .simulatorServices]
    if !appTopics.contains(topic), !optionalAppTopics.contains(topic), app != nil {
        throw TrailClientError(
            code: .invalidArgument,
            message: "--app only applies to the permissions, deepLinks, microphonePresets, App Data, perception, reactNative, "
                + "accessibilityTree, performance and simulatorServices topics.",
            details: [.init(key: "field", value: "app")]
        )
    }
    if optionalAppTopics.contains(topic), app?.isEmpty == true {
        throw TrailClientError(
            code: .invalidArgument,
            message: "--app needs a bundle identifier.",
            details: [.init(key: "field", value: "app")]
        )
    }
    if appTopics.contains(topic), app?.isEmpty ?? true {
        throw TrailClientError(
            code: .invalidArgument,
            message: "The \(topic.rawValue) topic needs --app <bundle identifier>.",
            details: [.init(key: "field", value: "app")]
        )
    }
    if topic == .screenReaderSpeech, once {
        throw TrailClientError(
            code: .invalidArgument,
            message: "screenReaderSpeech is an event topic with no current value; --once needs a state topic. "
                + "Use `trail screen-reader read speech` to read what the reader said.",
            details: [.init(key: "field", value: "once")]
        )
    }
    if topic == .crashes, once {
        throw TrailClientError(
            code: .invalidArgument,
            message: "crashes is an event topic with no current value; --once needs a state topic. "
                + "Use `trail crash list` to read the crashes already saved.",
            details: [.init(key: "field", value: "once")]
        )
    }
}

private func validateAppDataInput(topic: ObserveTopicArgument, source: String?, table: String?) throws {
    let needsSource = topic == .appDataContent || topic == .appDataTable
    if !needsSource, source != nil {
        throw TrailClientError(
            code: .invalidArgument,
            message: "--source only applies to the appDataContent and appDataTable topics.",
            details: [.init(key: "field", value: "source")]
        )
    }
    if needsSource, source?.isEmpty ?? true {
        throw TrailClientError(
            code: .invalidArgument,
            message: "The \(topic.rawValue) topic needs --source <source id>.",
            details: [.init(key: "field", value: "source")]
        )
    }
    if topic != .appDataTable, table != nil {
        throw TrailClientError(
            code: .invalidArgument,
            message: "--table only applies to the appDataTable topic.",
            details: [.init(key: "field", value: "table")]
        )
    }
    if topic == .appDataTable, table?.isEmpty ?? true {
        throw TrailClientError(
            code: .invalidArgument,
            message: "The appDataTable topic needs --table <name>.",
            details: [.init(key: "field", value: "table")]
        )
    }
}

extension AccessibilitySettingsReadMode: ExpressibleByArgument {}

/// The read parameters of the screen and tool topics, each refused on a topic that does not take it.
struct ObserveReadOptions: Sendable {
    let intervalMs: Int?
    let detail: AccessibilityTreeDetail?
    let include: [String]
    let pid: Int?
    let mode: AccessibilitySettingsReadMode?
}

/// Checks the read parameters against the topic; returns the accessibilityTree layers.
private func validateReadOptions(
    topic: ObserveTopicArgument,
    options: ObserveReadOptions
) throws -> Set<AccessibilityTreeLayer> {
    func refuse(_ field: String, _ message: String) -> TrailClientError {
        TrailClientError(code: .invalidArgument, message: message, details: [.init(key: "field", value: field)])
    }
    if let interval = options.intervalMs {
        guard topic == .perception || topic == .accessibilityTree else {
            throw refuse("intervalMs", "--interval-ms only applies to the perception and accessibilityTree topics.")
        }
        guard (250 ... 2_000).contains(interval) else {
            throw refuse("intervalMs", "--interval-ms must be within 250...2000.")
        }
    }
    if topic != .accessibilityTree, options.detail != nil {
        throw refuse("detail", "--detail only applies to the accessibilityTree topic.")
    }
    if topic != .accessibilityTree, !options.include.isEmpty {
        throw refuse("include", "--include only applies to the accessibilityTree topic.")
    }
    if let pid = options.pid {
        guard topic == .performance else {
            throw refuse("pid", "--pid only applies to the performance topic.")
        }
        guard pid > 0 else {
            throw refuse("pid", "A performance process ID must be positive.")
        }
    }
    if topic != .accessibilitySettings, options.mode != nil {
        throw refuse("mode", "--mode only applies to the accessibilitySettings topic.")
    }
    return try accessibilityTreeLayers(options.include)
}

/// The device topics that take no parameter beyond --device (and the optional ones checked above).
private func observeDeviceReading(
    topic: ObserveTopicArgument,
    deviceID: String,
    app: String?,
    options: ObserveReadOptions,
    layers: Set<AccessibilityTreeLayer>,
    once: Bool,
    json: Bool,
    environment: TrailCommandEnvironment
) async throws {
    let observe = environment.observe
    switch topic {
    case .accessibilityTree:
        try await runObserveReading(
            observe.accessibilityTree(deviceID, options.detail ?? .standard, app, layers, options.intervalMs),
            once: once, json: json, environment: environment, describe: observeAccessibilityTreeLine
        )
    case .screenGate:
        try await runObserve(
            stream: observe.screenGate(deviceID),
            once: once,
            json: json,
            environment: environment,
            encode: { try observeEncode(ObserveScreenGateJSON($0)) },
            describe: observeScreenGateLine
        )
    case .fold:
        try await runObserveReading(
            observe.fold(deviceID),
            once: once, json: json, environment: environment, describe: observeFoldLine
        )
    case .performance:
        try await runObserveReading(
            observe.performance(deviceID, app, options.pid),
            once: once, json: json, environment: environment, describe: observePerformanceLine
        )
    case .simulatorServices:
        try await runObserveReading(
            observe.simulatorServices(deviceID, app),
            once: once, json: json, environment: environment, describe: observeSimulatorServicesLine
        )
    case .accessibilitySettings:
        try await runObserveReading(
            observe.accessibilitySettings(deviceID, options.mode ?? .full),
            once: once, json: json, environment: environment, describe: observeAccessibilitySettingsLine
        )
    case .networkTraffic:
        try await runObserveReading(
            observe.networkTraffic(deviceID),
            once: once, json: json, environment: environment, describe: observeNetworkTrafficLine
        )
    case .biometricEnrollment:
        try await runObserveReading(
            observe.biometricEnrollment(deviceID),
            once: once, json: json, environment: environment, describe: observeBiometricEnrollmentLine
        )
    case .applications:
        try await runObserveReading(
            observe.applications(deviceID),
            once: once, json: json, environment: environment, describe: observeApplicationsLine
        )
    case .regional:
        try await runObserveReading(
            observe.regional(deviceID),
            once: once, json: json, environment: environment, describe: observeRegionalLine
        )
    case .rotationLock:
        try await runObserveReading(
            observe.rotationLock(deviceID),
            once: once, json: json, environment: environment, describe: observeRotationLockLine
        )
    default:
        throw TrailClientError(code: .internal, message: "\(topic.rawValue) is not a plain device reading topic.")
    }
}

/// `runObserve` for a reading topic: the JSON is the daemon's reading shape.
private func runObserveReading<Value: Encodable & Sendable>(
    _ stream: AsyncThrowingStream<TrailObserved<TrailObservedReading<Value>>, any Error>,
    once: Bool,
    json: Bool,
    environment: TrailCommandEnvironment,
    describe: @escaping @Sendable (TrailObservedReading<Value>, ObserveMark) -> String
) async throws {
    try await runObserve(
        stream: stream,
        once: once,
        json: json,
        environment: environment,
        encode: { try observeEncode(ObserveReadingJSON($0)) },
        describe: describe
    )
}

/// `trail devices --follow`: the device catalog through the same observation and rendering as
/// `trail observe devices`, until interrupted.
func followDevices(json: Bool, environment: TrailCommandEnvironment) async throws {
    try await runObserve(
        stream: environment.observe.devices(),
        once: false,
        json: json,
        environment: environment,
        encode: observeEncode,
        describe: observeDevicesLine
    )
}

private enum ObserveOutcome: Sendable {
    case finished
    case interrupted
}

func runObserve<Value: Sendable>(
    stream: AsyncThrowingStream<TrailObserved<Value>, any Error>,
    once: Bool,
    json: Bool,
    environment: TrailCommandEnvironment,
    encode: @escaping @Sendable (Value) throws -> Data,
    describe: @escaping @Sendable (Value, ObserveMark) -> String
) async throws {
    try await withThrowingTaskGroup(of: ObserveOutcome.self) { group in
        group.addTask {
            for try await observed in stream {
                try writeObserved(
                    observed,
                    json: json,
                    environment: environment,
                    encode: encode,
                    describe: describe
                )
                switch observed {
                case .value where once:
                    return .finished
                case let .stale(error) where once:
                    // A one-shot read has nothing to wait for through a reconnect.
                    throw error
                default:
                    break
                }
            }
            return .finished
        }
        group.addTask {
            await environment.waitForInterrupt()
            try Task.checkCancellation()
            return .interrupted
        }
        _ = try await group.next()
        group.cancelAll()
        do {
            while try await group.next() != nil {}
        } catch is CancellationError {
            // The loser of the race was cancelled on purpose; nothing is lost.
        }
    }
}

enum ObserveMark: Sendable {
    case revision(UInt64)
    case offset(UInt64)
}

private func writeObserved<Value: Sendable>(
    _ observed: TrailObserved<Value>,
    json: Bool,
    environment: TrailCommandEnvironment,
    encode: @Sendable (Value) throws -> Data,
    describe: @Sendable (Value, ObserveMark) -> String
) throws {
    if json {
        try environment.writeStreamOutput(try observedJSONLine(observed, encode: encode) + "\n")
        return
    }
    switch observed {
    case let .value(value, revision):
        try environment.writeStreamOutput(describe(value, .revision(revision)) + "\n")
    case let .event(value, offset):
        try environment.writeStreamOutput(describe(value, .offset(offset)) + "\n")
    case let .dropped(count):
        try environment.writeStreamOutput("dropped \(count) event(s): the reader was too slow\n")
    case .resynchronized:
        try environment.writeStreamOutput("resynchronized: history was lost, reload what you need\n")
    case let .stale(error):
        try environment.writeStreamOutput(
            "stale: \(terminalSafeLogText(error.message)); reconnecting\n"
        )
    case .current:
        try environment.writeStreamOutput("current: reconnected, nothing changed\n")
    }
}

private func observedJSONLine<Value: Sendable>(
    _ observed: TrailObserved<Value>,
    encode: @Sendable (Value) throws -> Data
) throws -> String {
    switch observed {
    case let .value(value, revision):
        return "{\"type\":\"value\",\"revision\":\(revision),\"value\":\(try observeText(encode(value)))}"
    case let .event(value, offset):
        return "{\"type\":\"event\",\"offset\":\(offset),\"event\":\(try observeText(encode(value)))}"
    case let .dropped(count):
        return "{\"type\":\"dropped\",\"count\":\(count)}"
    case .resynchronized:
        return "{\"type\":\"resynchronized\"}"
    case let .stale(error):
        let payload = try observeEncode(ObserveErrorJSON(error))
        return "{\"type\":\"stale\",\"error\":\(try observeText(payload))}"
    case .current:
        return "{\"type\":\"current\"}"
    }
}

private func observeText(_ data: Data) throws -> String {
    guard let text = String(data: data, encoding: .utf8) else {
        throw TrailClientError(
            code: .internal,
            message: "The observation could not be represented as UTF-8."
        )
    }
    return text
}

/// Same encoder settings as every other `--json` output of the CLI.
func observeEncode<Value: Encodable>(_ value: Value) throws -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
}

private struct ObserveSessionsJSON: Encodable {
    let sessions: [SessionSnapshot]
}

/// A reading in the daemon's reading shape: `{"state":"available","data":…}` (the same object as
/// the matching command's `--json` carries: `trail permissions list`, `trail camera health`,
/// `trail screen-reader status`…) or `{"state":"unavailable","error":…}`.
private struct ObserveReadingJSON<Value: Encodable & Sendable>: Encodable {
    let state: String
    let data: Value?
    let error: ObserveErrorJSON?

    init(_ reading: TrailObservedReading<Value>) {
        switch reading {
        case let .available(result):
            state = "available"
            data = result
            error = nil
        case let .unavailable(failure):
            state = "unavailable"
            data = nil
            error = ObserveErrorJSON(failure)
        }
    }
}

/// The `screenGate` topic's three readings, each in the reading shape.
private struct ObserveScreenGateJSON: Encodable {
    let protectedScreen: ObserveReadingJSON<ProtectedScreenResult>
    let deviceLock: ObserveReadingJSON<SessionProbeResult>
    let biometricPrompt: ObserveReadingJSON<BiometricPromptResult>

    init(_ gate: ScreenGate) {
        protectedScreen = ObserveReadingJSON(gate.protectedScreen)
        deviceLock = ObserveReadingJSON(gate.deviceLock)
        biometricPrompt = ObserveReadingJSON(gate.biometricPrompt)
    }
}

private struct ObserveCrashJSON: Encodable {
    let change: String
    let crash: CrashSummary
}

/// The error shape of the CLI's JSON envelopes.
private struct ObserveErrorJSON: Encodable {
    let code: String
    let message: String
    let retryable: Bool
    let correlationID: String
    let details: [TrailErrorDetail]
    let causes: [String]

    init(_ error: TrailClientError) {
        code = error.code.rawValue
        message = error.message
        retryable = error.retryable
        correlationID = error.correlationID
        details = error.details
        causes = error.causes.map(\.rawValue)
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case retryable
        case correlationID = "correlationId"
        case details
        case causes
    }
}

// MARK: - One concise line per message

func observePrefix(_ topic: String, _ mark: ObserveMark) -> String {
    switch mark {
    case let .revision(revision): "\(topic) rev=\(revision)"
    case let .offset(offset): "\(topic) #\(offset)"
    }
}

private func observeDevicesLine(_ list: DeviceList, mark: ObserveMark) -> String {
    let devices = list.devices.map {
        "\($0.reference) \(deviceStateText($0))" + (deviceLastSeenText($0).map { " (\($0))" } ?? "")
    }
    return observePrefix("devices", mark) + " count=\(devices.count)"
        + (devices.isEmpty ? "" : ": " + devices.joined(separator: ", "))
}

private func observeSessionsLine(_ sessions: [SessionSnapshot], mark: ObserveMark) -> String {
    let entries = sessions.map { "\($0.deviceID) \($0.state.rawValue)" }
    return observePrefix("sessions", mark) + " count=\(entries.count)"
        + (entries.isEmpty ? "" : ": " + entries.joined(separator: ", "))
}

private func observeApplicationContextLine(_ context: ApplicationContextSnapshot, mark: ObserveMark) -> String {
    let summary = applicationContextText(context)
        .split(separator: "\n")
        .map { $0.replacingOccurrences(of: "\t", with: " ") }
        .joined(separator: "; ")
    return observePrefix("applicationContext", mark) + " device=\(context.deviceID): "
        + terminalSafeLogText(summary, literal: true)
}

private func observePermissionsLine(
    _ reading: TrailObservedReading<AppPermissionsResult>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(result):
        let entries = result.permissions.map { "\($0.kind.rawValue) \($0.status.rawValue)" }
        return observePrefix("permissions", mark) + " device=\(result.deviceID) app=\(result.bundleID) "
            + "count=\(entries.count)" + (entries.isEmpty ? "" : ": " + entries.joined(separator: ", "))
    case let .unavailable(error):
        return observePrefix("permissions", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeCameraLine(
    _ reading: TrailObservedReading<CameraRuntimeHealthResult>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(result):
        let runtime = result.runtime
        let source = (runtime.activeSource ?? runtime.pendingSource).map { " source=\($0.kind.rawValue)" } ?? ""
        let application = runtime.applicationID.map { " app=\($0)" } ?? ""
        let diagnostic = runtime.diagnostic.map { " [\($0.code)]" } ?? ""
        return observePrefix("camera", mark) + " device=\(result.deviceID) state=\(runtime.state.rawValue) "
            + "healthy=\(result.healthy)" + source + application + diagnostic
    case let .unavailable(error):
        return observePrefix("camera", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeLocationTripLine(_ status: LocationTripStatus, mark: ObserveMark) -> String {
    let position = status.currentCoordinates.map { " at=\($0.latitude),\($0.longitude)" } ?? ""
    let progress = String(format: " %.0f%%", status.fractionCompleted * 100)
    let destination = status.destination.map { " to=" + terminalSafeLogText($0.name) } ?? ""
    let failure = status.failureDescription.map { " failure: " + terminalSafeLogText($0) } ?? ""
    return observePrefix("locationTrip", mark) + " device=\(status.deviceID) \(status.phase.rawValue)"
        + destination + progress + position + failure
}

private func observeLocationTripPathLine(_ path: LocationTripPath, mark: ObserveMark) -> String {
    let destination = path.destination.map { " to=" + terminalSafeLogText($0.name) } ?? ""
    return observePrefix("locationTripPath", mark) + " device=\(path.deviceID) revision=\(path.pathRevision)"
        + " points=\(path.points.count)" + destination
}

private func observeScreenReaderLine(
    _ reading: TrailObservedReading<ScreenReaderStateResult>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(result):
        return observePrefix("screenReader", mark) + " device=\(result.deviceID) "
            + "reader=\(result.state.reader.rawValue) "
            + (result.state.variant.map { "variant=\($0.rawValue) " } ?? "")
            + (result.state.enabled ? "on" : "off")
    case let .unavailable(error):
        return observePrefix("screenReader", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeScreenReaderCursorLine(
    _ reading: TrailObservedReading<ScreenReaderReadResult>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(result):
        guard let cursor = result.cursor else {
            return observePrefix("screenReaderCursor", mark) + " device=\(result.deviceID) none"
        }
        let element = cursor.elementID.map { " \($0)" } ?? ""
        let label = cursor.label.map { " " + terminalSafeLogText($0, literal: true) } ?? ""
        let rotor = cursor.rotor.map { " rotor=" + terminalSafeLogText($0, literal: true) } ?? ""
        return observePrefix("screenReaderCursor", mark) + " device=\(result.deviceID)" + element + label + rotor
    case let .unavailable(error):
        return observePrefix("screenReaderCursor", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeScreenReaderSpeechLine(_ utterance: ScreenReaderUtterance, mark: ObserveMark) -> String {
    let interrupted = utterance.interrupted == true ? " (interrupted)" : ""
    return observePrefix("screenReaderSpeech", mark) + " mark=\(utterance.mark) "
        + terminalSafeLogText(utterance.text, literal: true) + interrupted
}

private func observeNetworkConditionLine(
    _ reading: TrailObservedReading<NetworkConditionState>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(state):
        let condition = state.condition
        var parts = ["traffic=\(state.trafficID)", "profile=\(condition.profile.rawValue)"]
        if condition.offline {
            parts.append("offline")
        } else if condition.profile != .unlimited {
            parts += [
                "down=\(condition.downKbps)kbps", "up=\(condition.upKbps)kbps",
                "latency=\(condition.latencyMilliseconds)ms", "loss=\(condition.loss)",
            ]
        }
        return observePrefix("networkCondition", mark) + " " + parts.joined(separator: " ")
    case let .unavailable(error):
        return observePrefix("networkCondition", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeHostCamerasLine(
    _ reading: TrailObservedReading<HostCameraCatalogResult>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(result):
        let catalog = result.catalog
        var parts = ["device=\(result.deviceID)", "authorization=\(catalog.authorization.rawValue)", "cameras=\(catalog.devices.count)"]
        if let preferred = catalog.devices.first(where: { $0.isDefault == true }) {
            parts.append("default=\(preferred.id)")
        }
        return observePrefix("hostCameras", mark) + " " + parts.joined(separator: " ")
    case let .unavailable(error):
        return observePrefix("hostCameras", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeScreenGeometryLine(
    _ reading: TrailObservedReading<ScreenInfo>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(info):
        let geometry = info.geometry
        let viewport = geometry.viewportInScreenPoints
        var parts = [
            "device=\(info.deviceID)",
            "orientation=\(geometry.orientation.rawValue)",
            "viewport=\(observeNumber(viewport.width))x\(observeNumber(viewport.height))",
        ]
        if let pixels = geometry.pixelSize { parts.append("pixels=\(pixels.width)x\(pixels.height)") }
        if let physical = geometry.devicePhysicalOrientation { parts.append("physical=\(physical.rawValue)") }
        if let display = geometry.display { parts.append("display=\(display.identifier)") }
        return observePrefix("screenGeometry", mark) + " " + parts.joined(separator: " ")
    case let .unavailable(error):
        return observePrefix("screenGeometry", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

/// Whole points print without a decimal part (402, not 402.0).
private func observeNumber(_ value: Double) -> String {
    value == value.rounded() ? String(Int(value)) : String(value)
}

private func observeLocationLine(
    _ reading: TrailObservedReading<LocationReadbackResult>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(result):
        let state = switch result.state {
        case let .set(coordinates, provenance, revision):
            "at=\(coordinates.latitude),\(coordinates.longitude) via=\(provenance.rawValue) revision=\(revision)"
        case let .cleared(provenance, revision):
            "cleared via=\(provenance.rawValue) revision=\(revision)"
        }
        return observePrefix("location", mark) + " device=\(result.deviceID) " + state
    case let .unavailable(error):
        return observePrefix("location", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeLocationPlacesLine(_ library: LocationPlacesSnapshot, mark: ObserveMark) -> String {
    observePrefix("locationPlaces", mark) + " places=\(library.places.count)"
}

private func observeDeepLinksLine(_ collection: SavedDeepLinkCollection, mark: ObserveMark) -> String {
    let links = collection.links.map { terminalSafeLogText($0.name, literal: true) }
    return observePrefix("deepLinks", mark) + " app=\(collection.applicationID) count=\(links.count)"
        + (links.isEmpty ? "" : ": " + links.joined(separator: ", "))
}

private func observeAppDataSourcesLine(
    _ reading: TrailObservedReading<AppDataSourceList>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(list):
        let sources = list.sources.map { "\($0.kind.rawValue) " + terminalSafeLogText($0.sourceID, literal: true) }
        return observePrefix("appDataSources", mark) + " app=\(list.applicationID) count=\(sources.count)"
            + (sources.isEmpty ? "" : ": " + sources.joined(separator: ", "))
    case let .unavailable(error):
        return observePrefix("appDataSources", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeAppDataContentLine(
    _ reading: TrailObservedReading<AppDataContentResult>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(content):
        let entries = content.groups.reduce(0) { $0 + $1.entries.count }
        return observePrefix("appDataContent", mark) + " app=\(content.applicationID) source="
            + terminalSafeLogText(content.sourceID, literal: true)
            + " kind=\(content.kind.rawValue) entries=\(entries) tables=\(content.tables.count)"
    case let .unavailable(error):
        return observePrefix("appDataContent", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeAppDataTableLine(
    _ reading: TrailObservedReading<AppDataTableResult>,
    mark: ObserveMark
) -> String {
    switch reading {
    case let .available(page):
        return observePrefix("appDataTable", mark) + " table=" + terminalSafeLogText(page.table, literal: true)
            + " rows=\(page.rows.count)/\(page.totalRows) offset=\(page.offset)"
    case let .unavailable(error):
        return observePrefix("appDataTable", mark) + " unavailable [\(error.code.rawValue)]: "
            + terminalSafeLogText(error.message)
    }
}

private func observeDeviceDriversLine(_ value: DeviceDrivers, mark: ObserveMark) -> String {
    let suffix = value.controller.map { driver in
        let name = driver.client.name.map { "\"\(terminalSafeLogText($0))\"" } ?? driver.client.instanceID
        return " controller=\(name)(\(driver.client.kind.rawValue))"
    } ?? ""
    return observePrefix("deviceDrivers", mark) + " device=\(value.deviceID) " + deviceDriversText(value.drivers) + suffix
}

/// One reading's line: `describe` for an available value, the error for an unavailable one.
private func observeReadingLine<Value>(
    _ topic: String,
    _ reading: TrailObservedReading<Value>,
    mark: ObserveMark,
    describe: (Value) -> String
) -> String {
    switch reading {
    case let .available(value):
        observePrefix(topic, mark) + " " + describe(value)
    case let .unavailable(error):
        observePrefix(topic, mark) + " unavailable [\(error.code.rawValue)]: " + terminalSafeLogText(error.message)
    }
}

private func observePerceptionLine(_ reading: TrailObservedReading<PerceptionSnapshot>, mark: ObserveMark) -> String {
    observeReadingLine("perception", reading, mark: mark) { snapshot in
        var parts = [
            "device=\(snapshot.deviceID)", "app=\(snapshot.applicationID)",
            "elements=\(snapshot.elements.count)", "quality=\(snapshot.quality.rawValue)",
        ]
        if let readiness = snapshot.readiness { parts.append("readiness=\(readiness.rawValue)") }
        if snapshot.keyboardVisible == true { parts.append("keyboard") }
        return parts.joined(separator: " ")
    }
}

private func observeAccessibilityTreeLine(
    _ reading: TrailObservedReading<AccessibilityTreeResult>,
    mark: ObserveMark
) -> String {
    observeReadingLine("accessibilityTree", reading, mark: mark) { tree in
        var parts = ["device=\(tree.deviceID)", "detail=\(tree.detail.rawValue)", "elements=\(tree.elementCount)"]
        if let app = tree.applicationID { parts.insert("app=\(app)", at: 1) }
        if let truncation = tree.truncation { parts.append("truncated=\(truncation)") }
        return parts.joined(separator: " ")
    }
}

private func observeScreenGateLine(_ gate: ScreenGate, mark: ObserveMark) -> String {
    func part<Value>(_ name: String, _ reading: TrailObservedReading<Value>, _ describe: (Value) -> String) -> String {
        switch reading {
        case let .available(value): "\(name)=\(describe(value))"
        case let .unavailable(error):
            // The reason says which kind of unavailable (`device_locked`, `device_disconnected`).
            if let reason = error.details.first(where: { $0.key == "reason" })?.value {
                "\(name)=unavailable[\(error.code.rawValue):\(reason)]"
            } else {
                "\(name)=unavailable[\(error.code.rawValue)]"
            }
        }
    }
    let parts = [
        part("protectedScreen", gate.protectedScreen) { $0.protectedScreen?.kind.rawValue ?? "none" },
        part("lock", gate.deviceLock) { $0.deviceLock?.rawValue ?? "none" },
        part("biometricPrompt", gate.biometricPrompt) { $0.active ? $0.modality.rawValue : "none" },
    ]
    return observePrefix("screenGate", mark) + " " + parts.joined(separator: " ")
}

private func observeFoldLine(_ reading: TrailObservedReading<DeviceFoldResult>, mark: ObserveMark) -> String {
    observeReadingLine("fold", reading, mark: mark) { result in
        let state = result.state
        var parts = ["device=\(result.deviceID)", "posture=\(state.posture.rawValue)"]
        if let hinge = state.hingeAngleDegrees { parts.append("hinge=\(observeNumber(hinge))") }
        if let pose = state.pose { parts.append("pose=\(pose.rawValue)") }
        parts.append("display=\(state.displayIdentifier)")
        return parts.joined(separator: " ")
    }
}

private func observePerformanceLine(_ reading: TrailObservedReading<PerformanceSample>, mark: ObserveMark) -> String {
    observeReadingLine("performance", reading, mark: mark) { sample in
        var parts = ["device=\(sample.deviceID)"]
        if let app = sample.applicationID { parts.append("app=\(app)") }
        if let pid = sample.selectedProcessID { parts.append("pid=\(pid)") }
        if let cpu = sample.metrics.cpuPercent { parts.append(String(format: "cpu=%.1f%%", cpu)) }
        if let memory = sample.metrics.residentMemoryBytes { parts.append("memory=\(memory / 1_048_576)MB") }
        if let hang = sample.metrics.hang { parts.append("hang=\(hang.state.rawValue)") }
        return parts.joined(separator: " ")
    }
}

private func observeSimulatorServicesLine(
    _ reading: TrailObservedReading<TrailSimulatorProfile>,
    mark: ObserveMark
) -> String {
    observeReadingLine("simulatorServices", reading, mark: mark) { profile in
        var parts = ["slim=\(profile.slimEnabled ? "on" : "off")"]
        if let deviceID = profile.deviceID { parts.insert("device=\(deviceID)", at: 0) }
        if let state = profile.state {
            parts.append("condition=\(state.condition.rawValue)")
            parts.append("disabled=\(state.effectiveDisabled.count)")
            if !state.lost.isEmpty { parts.append("lost=\(state.lost.count)") }
        }
        return parts.joined(separator: " ")
    }
}

private func observeAccessibilitySettingsLine(
    _ reading: TrailObservedReading<AccessibilitySettingsResult>,
    mark: ObserveMark
) -> String {
    observeReadingLine("accessibilitySettings", reading, mark: mark) { result in
        let values = result.settings.compactMap { setting in
            setting.value.map { "\(setting.key.rawValue)=" + terminalSafeLogText($0, literal: true) }
        }
        return "device=\(result.deviceID) mode=\(result.mode.rawValue)"
            + (values.isEmpty ? "" : ": " + values.joined(separator: ", "))
    }
}

private func observeReactNativeLine(_ reading: TrailObservedReading<ReactNativeStatus>, mark: ObserveMark) -> String {
    observeReadingLine("reactNative", reading, mark: mark) { status in
        var parts = ["device=\(status.deviceID)", "app=\(status.applicationID)", "state=\(status.state.rawValue)"]
        if let metro = status.metro { parts.append("metro=\(metro)") }
        if let version = status.target?.reactNativeVersion { parts.append("reactNative=\(version)") }
        return parts.joined(separator: " ")
    }
}

private func observeNetworkTrafficLine(_ reading: TrailObservedReading<NetworkTrafficState>, mark: ObserveMark) -> String {
    observeReadingLine("networkTraffic", reading, mark: mark) { state in
        var parts = ["device=\(state.deviceID)", "lifecycle=\(state.lifecycle.rawValue)"]
        if let traffic = state.trafficID { parts.append("traffic=\(traffic)") }
        if let app = state.applicationID { parts.append("app=\(app)") }
        if let source = state.source { parts.append("source=\(source.rawValue)") }
        parts.append("connections=\(state.openConnectionCount)")
        return parts.joined(separator: " ")
    }
}

private func observeBiometricEnrollmentLine(
    _ reading: TrailObservedReading<BiometricEnrollmentResult>,
    mark: ObserveMark
) -> String {
    observeReadingLine("biometricEnrollment", reading, mark: mark) { result in
        "device=\(result.deviceID) enrolled=\(result.enrolled)"
            + (result.sensor.map { " sensor=\($0.rawValue)" } ?? "")
    }
}

private func observeQuitSettingsLine(_ settings: TrailQuitSettings, mark: ObserveMark) -> String {
    observePrefix("quitSettings", mark)
        + " keepInMenuBar=\(settings.keepInMenuBar) devicesOnQuit=\(settings.devicesOnQuit.rawValue)"
}

private func observeHostReadinessLine(_ report: HostReadinessReport, mark: ObserveMark) -> String {
    let probes = report.probes.map { probe -> String in
        var text = "\(probe.adapterID) \(probe.status.rawValue)"
        if let toolchain = probe.toolchain {
            text += " xcode=\(toolchain.version)"
            if let selected = toolchain.selectedVersion { text += " (selected \(selected))" }
        }
        let attention = probe.physicalDevices.filter { $0.checks.contains { $0.status != .passed } }.count
        if attention > 0 { text += " attention=\(attention)" }
        return text
    }
    return observePrefix("hostReadiness", mark) + " canUseTrail=\(report.canUseTrail)"
        + (probes.isEmpty ? "" : ": " + probes.joined(separator: ", "))
}

private func observeToolsetsLine(_ settings: TrailToolsetSettings, mark: ObserveMark) -> String {
    let enabled = TrailToolset.allCases.filter { settings.enabled.contains($0) }.map(\.rawValue)
    return observePrefix("toolsets", mark) + " enabled=" + enabled.joined(separator: ",")
}

private func observeNetworkSharingLine(_ status: TrailNetworkSharingStatus, mark: ObserveMark) -> String {
    observePrefix("networkSharing", mark) + " enabled=\(status.enabled) listening=\(status.listening)"
        + " domains=" + status.domains.joined(separator: ",")
        + " devices=\(status.devices.count) inUse=\(status.devices.count { $0.inUse })"
}

private func observeDeviceArtLine(_ art: DeviceArtState, mark: ObserveMark) -> String {
    observePrefix("deviceArt", mark) + " profiles=" + (art.profiles.isEmpty ? "none" : art.profiles.joined(separator: ","))
}

private func observeDevicePairingsLine(_ list: PhysicalDevicePairingList, mark: ObserveMark) -> String {
    let attempts = list.pairings.map { pairing in
        var text = "\(pairing.id) \(pairing.method.rawValue) \(pairing.state.rawValue)"
        if let deviceID = pairing.deviceID { text += " \(deviceID)" }
        if let diagnostic = pairing.diagnostic { text += " [\(diagnostic.code)]" }
        return text
    }
    return observePrefix("devicePairings", mark) + " count=\(attempts.count)"
        + (attempts.isEmpty ? "" : ": " + attempts.joined(separator: ", "))
}

private func observeCommandLinkLine(_ link: CommandLinkState, mark: ObserveMark) -> String {
    var line = observePrefix("commandLink", mark) + " state=\(link.state.rawValue)"
    if let target = link.target { line += " target=\(target)\(link.targetExists == false ? " (missing)" : "")" }
    if let version = link.targetVersion { line += " version=\(version)" }
    return line + " channel=\(link.channel.rawValue)"
}

private func observeCapturesLine(_ list: CaptureListResult, mark: ObserveMark) -> String {
    let recording = list.captures.filter { $0.phase == .recording }.count
    var line = observePrefix("captures", mark) + " count=\(list.captures.count)"
    if recording > 0 { line += " recording=\(recording)" }
    if let newest = list.captures.first {
        line += " newest=\(newest.captureID) \(newest.kind.rawValue) \(newest.phase.rawValue)"
    }
    let receipts = list.captures.lazy.flatMap { $0.exports ?? [] }
    if let latest = receipts.max(by: { $0.startedAt < $1.startedAt }) {
        line += " latestExport=\(latest.exportID) \(latest.phase.rawValue)"
        if latest.phase == .rendering, let progress = latest.progress { line += " \(progress)%" }
    }
    return line
}

private func observeApplicationsLine(_ reading: TrailObservedReading<ApplicationList>, mark: ObserveMark) -> String {
    observeReadingLine("applications", reading, mark: mark) { list in
        let user = list.applications.filter { !$0.isSystem }.count
        return "count=\(list.applications.count) user=\(user)"
            + (list.selectedApplicationID.map { " selected=\($0)" } ?? "")
    }
}

private func observeRegionalLine(_ reading: TrailObservedReading<RegionalSettingsResult>, mark: ObserveMark) -> String {
    observeReadingLine("regional", reading, mark: mark) { result in
        let settings = result.settings
        var parts = ["device=\(result.deviceID)", "languages=\(settings.languages.joined(separator: ","))"]
        if let region = settings.region { parts.append("region=\(region)") }
        parts.append("timeZone=\(settings.effectiveTimeZone)")
        return parts.joined(separator: " ")
    }
}

private func observeRotationLockLine(
    _ reading: TrailObservedReading<DeviceRotationLockResult>,
    mark: ObserveMark
) -> String {
    observeReadingLine("rotationLock", reading, mark: mark) { result in
        let state = result.state
        var parts = ["device=\(result.deviceID)", "automatic=\(state.automatic)", "changedByTrail=\(state.changedByTrail)"]
        if let turns = state.lockedTurns { parts.append("lockedTurns=\(turns)") }
        return parts.joined(separator: " ")
    }
}

private func observeCrashLine(_ change: CrashChange, mark: ObserveMark) -> String {
    let crash = change.crash
    return observePrefix("crashes", mark) + " \(change.kind.rawValue) \(crash.id) \(crash.kind.rawValue) "
        + "\(crash.applicationID ?? crash.processName) "
        + terminalSafeLogText(crash.headline ?? "No message or exception was recorded.")
}
