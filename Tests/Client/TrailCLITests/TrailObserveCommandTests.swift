import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI observe")
struct TrailObserveCommandTests {
    @Test("observe takes a topic, --device, --json and --once")
    func commandSurface() async throws {
        let command = try await TrailCommand.asyncParseAsRoot([
            "observe", "applicationContext", "--device", "ios:one", "--json", "--once",
        ])
        let observe = try #require(command as? ObserveCommand)
        #expect(observe.topic == .applicationContext)
        #expect(observe.device == "ios:one")
        #expect(observe.json)
        #expect(observe.once)
        await #expect(throws: (any Error).self) {
            _ = try await TrailCommand.asyncParseAsRoot(["observe", "nope"])
        }
        let parsedPermissions = try await TrailCommand.asyncParseAsRoot([
            "observe", "permissions", "--device", "ios:one", "--app", "dev.trail.Sample",
        ])
        let permissions = try #require(parsedPermissions as? ObserveCommand)
        #expect(permissions.topic == .permissions)
        #expect(permissions.app == "dev.trail.Sample")
    }

    @Test("devices prints one concise line per message until the stream ends")
    func humanLines() async throws {
        let capture = ObserveCapture()
        let environment = observeEnvironment(
            capture: capture,
            devices: {
                observeStream([
                    .value(observeDevices(["ios:one"]), revision: 1),
                    .stale(TrailClientError(code: .daemonUnavailable, message: "lost")),
                    .current,
                    .value(observeDevices(["ios:one", "ios:two"]), revision: 2),
                    .dropped(count: 3),
                    .resynchronized,
                ])
            }
        )

        try await TrailCommand.execute(arguments: ["observe", "devices"], environment: environment)

        let lines = capture.standardOutput.split(separator: "\n").map(String.init)
        #expect(lines == [
            "devices rev=1 count=1: ios:one started",
            "stale: lost; reconnecting",
            "current: reconnected, nothing changed",
            "devices rev=2 count=2: ios:one started, ios:two started",
            "dropped 3 event(s): the reader was too slow",
            "resynchronized: history was lost, reload what you need",
        ])
    }

    @Test("--json is NDJSON with one typed object per message")
    func jsonLines() async throws {
        let capture = ObserveCapture()
        let environment = observeEnvironment(
            capture: capture,
            devices: {
                observeStream([
                    .value(observeDevices(["ios:one"]), revision: 4),
                    .stale(TrailClientError(code: .daemonUnavailable, message: "lost", retryable: true)),
                    .current,
                    .dropped(count: 2),
                    .resynchronized,
                ])
            }
        )

        try await TrailCommand.execute(arguments: ["observe", "devices", "--json"], environment: environment)

        let objects = try capture.standardOutput.split(separator: "\n").map { try decodeObserveObject(String($0)) }
        #expect(objects.map { $0["type"] as? String } == [
            "value", "stale", "current", "dropped", "resynchronized",
        ])
        #expect(objects[0]["revision"] as? Int == 4)
        let value = try #require(objects[0]["value"] as? [String: Any])
        #expect((value["devices"] as? [[String: Any]])?.count == 1)
        let error = try #require(objects[1]["error"] as? [String: Any])
        #expect(error["code"] as? String == "daemon_unavailable")
        #expect(error["retryable"] as? Bool == true)
        #expect(objects[3]["count"] as? Int == 2)
    }

    @Test("sessions encode as a sessions list")
    func sessionsJSON() async throws {
        let capture = ObserveCapture()
        let environment = observeEnvironment(
            capture: capture,
            sessions: { observeStream([.value([observeSession("ios:one")], revision: 9)]) }
        )

        try await TrailCommand.execute(arguments: ["observe", "sessions", "--json"], environment: environment)

        let object = try decodeObserveObject(capture.standardOutput.trimmingCharacters(in: .newlines))
        let value = try #require(object["value"] as? [String: Any])
        #expect((value["sessions"] as? [[String: Any]])?.count == 1)
        #expect(object["revision"] as? Int == 9)
    }

    @Test("crashes are events with an offset, as JSON and as text")
    func crashEvents() async throws {
        let change = CrashChange(kind: .created, crash: TrailCrashCommandTests.crash)

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "crashes", "--json"],
            environment: observeEnvironment(
                capture: json,
                crashes: { observeStream([.event(change, offset: 41)]) }
            )
        )
        let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
        #expect(object["type"] as? String == "event")
        #expect(object["offset"] as? Int == 41)
        let event = try #require(object["event"] as? [String: Any])
        #expect(event["change"] as? String == "created")
        #expect((event["crash"] as? [String: Any])?["id"] as? String == TrailCrashCommandTests.crash.id)

        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "crashes"],
            environment: observeEnvironment(
                capture: text,
                crashes: { observeStream([.event(change, offset: 41)]) }
            )
        )
        #expect(text.standardOutput.hasPrefix("crashes #41 created \(TrailCrashCommandTests.crash.id) "))
        #expect(text.standardOutput.split(separator: "\n").count == 1)
    }

    @Test("--once prints the first value and exits while the stream stays open")
    func once() async throws {
        let capture = ObserveCapture()
        let environment = observeEnvironment(
            capture: capture,
            devices: {
                observeStream([
                    .value(observeDevices(["ios:one"]), revision: 1),
                    .value(observeDevices(["ios:two"]), revision: 2),
                ], keepOpen: true)
            }
        )

        try await TrailCommand.execute(arguments: ["observe", "devices", "--once"], environment: environment)

        #expect(capture.standardOutput == "devices rev=1 count=1: ios:one started\n")
    }

    @Test("an interrupt ends a live observation successfully")
    func interrupt() async throws {
        let capture = ObserveCapture()
        let environment = observeEnvironment(
            capture: capture,
            interruptAfter: .milliseconds(150),
            devices: {
                observeStream([.value(observeDevices(["ios:one"]), revision: 1)], keepOpen: true)
            }
        )

        try await TrailCommand.execute(arguments: ["observe", "devices"], environment: environment)

        #expect(capture.standardOutput == "devices rev=1 count=1: ios:one started\n")
    }

    @Test("applicationContext observes --device, or TRAIL_DEVICE")
    func applicationContextDevice() async throws {
        let seen = ObserveSeen()
        let capture = ObserveCapture()
        func environment(variables: [String: String]) -> TrailCommandEnvironment {
            observeEnvironment(
                capture: capture,
                variables: variables,
                applicationContext: { deviceID in
                    seen.append(deviceID)
                    return observeStream([.value(observeContext(deviceID), revision: 1)])
                }
            )
        }

        try await TrailCommand.execute(
            arguments: ["observe", "applicationContext", "--device", "ios:explicit"],
            environment: environment(variables: ["TRAIL_DEVICE": "ios:environment"])
        )
        try await TrailCommand.execute(
            arguments: ["observe", "applicationContext"],
            environment: environment(variables: ["TRAIL_DEVICE": "ios:environment"])
        )

        try await TrailCommand.execute(
            arguments: ["observe", "applicationContext"],
            environment: environment(variables: [:])
        )

        #expect(seen.all == ["ios:explicit", "ios:environment", "@started"])
        #expect(capture.standardOutput.contains("applicationContext rev=1 device=ios:explicit: Focused: Home Screen"))
    }

    @Test("permissions observes --device and --app, as text and as NDJSON readings")
    func permissionsReadings() async throws {
        let seen = ObserveSeen()
        let stream: @Sendable (String, String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppPermissionsResult>>, any Error> = {
                deviceID, applicationID in
                seen.append("\(deviceID) \(applicationID)")
                return observeStream([
                    .value(.available(observePermissions(deviceID, applicationID, status: .denied)), revision: 1),
                    .value(
                        .unavailable(TrailClientError(code: .capabilityUnavailable, message: "no session")),
                        revision: 2
                    ),
                    .value(.available(observePermissions(deviceID, applicationID, status: .granted)), revision: 3),
                ])
            }

        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "permissions", "--device", "ios:one", "--app", "dev.trail.Sample"],
            environment: observeEnvironment(capture: text, permissions: stream)
        )
        #expect(text.standardOutput.split(separator: "\n").map(String.init) == [
            "permissions rev=1 device=ios:one app=dev.trail.Sample count=1: camera denied",
            "permissions rev=2 unavailable [capability_unavailable]: no session",
            "permissions rev=3 device=ios:one app=dev.trail.Sample count=1: camera granted",
        ])

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "permissions", "--device", "ios:one", "--app", "dev.trail.Sample", "--json"],
            environment: observeEnvironment(capture: json, permissions: stream)
        )
        let objects = try json.standardOutput.split(separator: "\n").map { try decodeObserveObject(String($0)) }
        #expect(objects.map { $0["revision"] as? Int } == [1, 2, 3])
        let available = try #require(objects[0]["value"] as? [String: Any])
        #expect(available["state"] as? String == "available")
        #expect((available["data"] as? [String: Any])?["bundleID"] as? String == "dev.trail.Sample")
        let unavailable = try #require(objects[1]["value"] as? [String: Any])
        #expect(unavailable["state"] as? String == "unavailable")
        #expect(unavailable["data"] == nil)
        #expect((unavailable["error"] as? [String: Any])?["code"] as? String == "capability_unavailable")

        #expect(seen.all == ["ios:one dev.trail.Sample", "ios:one dev.trail.Sample"])
    }

    @Test("screenReader and screenReaderSpeech observe --device, as text and as NDJSON")
    func screenReaderTopics() async throws {
        let seen = ObserveSeen()
        let off = try observeScreenReaderState("ios:one", enabled: false)
        let on = try observeScreenReaderState("ios:one", enabled: true)
        let phrase = try observeUtterance("Settings", mark: 4)
        let state: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderStateResult>>, any Error> = {
                deviceID in
                seen.append("screenReader \(deviceID)")
                return observeStream([.value(.available(off), revision: 1), .value(.available(on), revision: 2)])
            }
        let speech: @Sendable (String) -> AsyncThrowingStream<TrailObserved<ScreenReaderUtterance>, any Error> = {
            deviceID in
            seen.append("screenReaderSpeech \(deviceID)")
            return observeStream([.event(phrase, offset: 1)])
        }

        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "screenReader", "--device", "ios:one"],
            environment: observeEnvironment(capture: text, screenReader: state)
        )
        #expect(text.standardOutput.split(separator: "\n").map(String.init) == [
            "screenReader rev=1 device=ios:one reader=voiceOver off",
            "screenReader rev=2 device=ios:one reader=voiceOver on",
        ])

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "screenReader", "--device", "ios:one", "--json", "--once"],
            environment: observeEnvironment(capture: json, screenReader: state)
        )
        let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
        let value = try #require(object["value"] as? [String: Any])
        #expect(value["state"] as? String == "available")
        #expect(((value["data"] as? [String: Any])?["state"] as? [String: Any])?["enabled"] as? Bool == false)

        let spoken = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "screenReaderSpeech", "--device", "ios:one"],
            environment: observeEnvironment(capture: spoken, screenReaderSpeech: speech)
        )
        #expect(spoken.standardOutput == "screenReaderSpeech #1 mark=4 Settings\n")

        #expect(seen.all == ["screenReader ios:one", "screenReader ios:one", "screenReaderSpeech ios:one"])
    }

    @Test("hostCameras observe --device, as text and as NDJSON")
    func hostCamerasTopic() async throws {
        let seen = ObserveSeen()
        let hostCameras: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<HostCameraCatalogResult>>, any Error> = {
                deviceID in
                seen.append("hostCameras \(deviceID)")
                return observeStream([
                    .value(.available(observeHostCameras(deviceID)), revision: 1),
                    .value(
                        .unavailable(TrailClientError(code: .capabilityUnavailable, message: "no camera")),
                        revision: 2
                    ),
                ])
            }

        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "hostCameras", "--device", "ios:one"],
            environment: observeEnvironment(capture: text, hostCameras: hostCameras)
        )
        #expect(text.standardOutput.split(separator: "\n").map(String.init) == [
            "hostCameras rev=1 device=ios:one authorization=authorized cameras=1 default=cam-1",
            "hostCameras rev=2 unavailable [capability_unavailable]: no camera",
        ])

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "hostCameras", "--device", "ios:one", "--json", "--once"],
            environment: observeEnvironment(capture: json, hostCameras: hostCameras)
        )
        let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
        let reading = try #require(object["value"] as? [String: Any])
        #expect(reading["state"] as? String == "available")
        #expect(((reading["data"] as? [String: Any])?["catalog"] as? [String: Any])?["authorization"] as? String == "authorized")
        #expect(seen.all == ["hostCameras ios:one", "hostCameras ios:one"])
    }

    @Test("screenGeometry observe --device, as text and as NDJSON")
    func screenGeometryTopic() async throws {
        let seen = ObserveSeen()
        let screenGeometry: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenInfo>>, any Error> = { deviceID in
                seen.append("screenGeometry \(deviceID)")
                return observeStream([
                    .value(.available(observeScreenInfo(deviceID, width: 402, height: 874, orientation: .portrait)), revision: 1),
                    .value(.available(observeScreenInfo(deviceID, width: 874, height: 402, orientation: .landscape)), revision: 2),
                ])
            }

        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "screenGeometry", "--device", "ios:one"],
            environment: observeEnvironment(capture: text, screenGeometry: screenGeometry)
        )
        #expect(text.standardOutput.split(separator: "\n").map(String.init) == [
            "screenGeometry rev=1 device=ios:one orientation=portrait viewport=402x874 pixels=1206x2622",
            "screenGeometry rev=2 device=ios:one orientation=landscape viewport=874x402 pixels=2622x1206",
        ])

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "screenGeometry", "--device", "ios:one", "--json", "--once"],
            environment: observeEnvironment(capture: json, screenGeometry: screenGeometry)
        )
        let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
        let reading = try #require(object["value"] as? [String: Any])
        #expect(reading["state"] as? String == "available")
        #expect(((reading["data"] as? [String: Any])?["geometry"] as? [String: Any])?["orientation"] as? String == "portrait")
        #expect(seen.all == ["screenGeometry ios:one", "screenGeometry ios:one"])
    }

    @Test("camera and locationTrip observe --device, as text and as NDJSON")
    func cameraAndLocationTrip() async throws {
        let seen = ObserveSeen()
        let camera: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<TrailObservedReading<CameraRuntimeHealthResult>>, any Error> = {
                deviceID in
                seen.append("camera \(deviceID)")
                return observeStream([
                    .value(.available(observeCamera(deviceID)), revision: 1),
                    .value(
                        .unavailable(TrailClientError(code: .capabilityUnavailable, message: "no camera")),
                        revision: 2
                    ),
                ])
            }
        let trip: @Sendable (String)
            -> AsyncThrowingStream<TrailObserved<LocationTripStatus>, any Error> = { deviceID in
                seen.append("locationTrip \(deviceID)")
                return observeStream([.value(observeTrip(deviceID, phase: .playing), revision: 3)])
            }

        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "camera", "--device", "ios:one"],
            environment: observeEnvironment(capture: text, camera: camera)
        )
        #expect(text.standardOutput.split(separator: "\n").map(String.init) == [
            "camera rev=1 device=ios:one state=off healthy=true",
            "camera rev=2 unavailable [capability_unavailable]: no camera",
        ])

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "camera", "--device", "ios:one", "--json", "--once"],
            environment: observeEnvironment(capture: json, camera: camera)
        )
        let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
        let reading = try #require(object["value"] as? [String: Any])
        #expect(reading["state"] as? String == "available")
        #expect((reading["data"] as? [String: Any])?["healthy"] as? Bool == true)

        let location = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "locationTrip", "--device", "ios:one"],
            environment: observeEnvironment(capture: location, locationTrip: trip)
        )
        #expect(location.standardOutput == "locationTrip rev=3 device=ios:one playing 0%\n")

        #expect(seen.all == ["camera ios:one", "camera ios:one", "locationTrip ios:one"])
    }

    @Test("deviceDrivers prints who uses the device, idle ones marked, and nobody when empty")
    func deviceDriversTopic() async throws {
        let drivers: @Sendable (String) -> AsyncThrowingStream<TrailObserved<DeviceDrivers>, any Error> = {
            deviceID in
            observeStream([
                .value(DeviceDrivers(deviceID: deviceID, drivers: [
                    DeviceDriver(
                        client: TrailClientAuthor(kind: .desktop, instanceID: "desktop-1", name: "Trail · lane"),
                        active: true,
                        sinceMonotonicNanoseconds: 1
                    ),
                    DeviceDriver(
                        client: TrailClientAuthor(kind: .cli, instanceID: "cli-claude-s1", name: "Claude Code"),
                        active: false,
                        sinceMonotonicNanoseconds: 2
                    ),
                    DeviceDriver(
                        client: TrailClientAuthor(kind: .mcp, instanceID: "mcp-1", name: nil),
                        active: true,
                        sinceMonotonicNanoseconds: 3
                    ),
                ]), revision: 4),
                .value(DeviceDrivers(deviceID: deviceID, drivers: []), revision: 5),
            ])
        }
        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "deviceDrivers", "--device", "ios:one"],
            environment: observeEnvironment(capture: text, deviceDrivers: drivers)
        )
        #expect(text.standardOutput.split(separator: "\n").map(String.init) == [
            "deviceDrivers rev=4 device=ios:one in use by \"Trail · lane\" (desktop), "
                + "\"Claude Code\" (cli, idle), mcp-1 (mcp)",
            "deviceDrivers rev=5 device=ios:one in use by nobody",
        ])

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "deviceDrivers", "--device", "ios:one", "--json", "--once"],
            environment: observeEnvironment(capture: json, deviceDrivers: drivers)
        )
        let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
        let value = try #require(object["value"] as? [String: Any])
        #expect(value["deviceId"] as? String == "ios:one")
        let first = try #require((value["drivers"] as? [[String: Any]])?.first)
        #expect((first["client"] as? [String: Any])?["instanceId"] as? String == "desktop-1")
        #expect(first["active"] as? Bool == true)
    }

    @Test("devices --follow re-prints the list on every change, as text and as the observe NDJSON")
    func devicesFollow() async throws {
        let stream: @Sendable () -> AsyncThrowingStream<TrailObserved<DeviceList>, any Error> = {
            observeStream([
                .value(observeDevices(["ios:one"]), revision: 1),
                .value(observeDevices(["ios:one", "ios:two"]), revision: 2),
            ])
        }

        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["devices", "--follow"],
            environment: observeEnvironment(capture: text, devices: stream)
        )
        #expect(text.standardOutput.split(separator: "\n").map(String.init) == [
            "devices rev=1 count=1: ios:one started",
            "devices rev=2 count=2: ios:one started, ios:two started",
        ])

        let followed = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["devices", "list", "--follow", "--json"],
            environment: observeEnvironment(capture: followed, devices: stream)
        )
        let observed = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "devices", "--json"],
            environment: observeEnvironment(capture: observed, devices: stream)
        )
        #expect(followed.standardOutput == observed.standardOutput)
    }

    @Test("each screen and tool topic prints its first reading, with its parameters")
    func screenAndToolTopics() async throws {
        let seen = ObserveSeen()
        let missing = TrailClientError(code: .capabilityUnavailable, message: "not here")
        @Sendable func first<Value: Sendable>(_ label: String) -> AsyncThrowingStream<TrailObserved<TrailObservedReading<Value>>, any Error> {
            seen.append(label)
            return observeStream([.value(.unavailable(missing), revision: 1)])
        }
        let configure: (inout TrailCommandObservationEnvironment) -> Void = { observe in
            observe.perception = { first("perception \($0) \($1) \($2.map { String($0) } ?? "-")") }
            observe.accessibilityTree = { deviceID, detail, app, layers, interval in
                first("accessibilityTree \(deviceID) \(detail.rawValue) \(app ?? "-") "
                    + "\(layers.map(\.rawValue).sorted().joined(separator: ",")) \(interval.map { String($0) } ?? "-")")
            }
            observe.fold = { first("fold \($0)") }
            observe.performance = { first("performance \($0) \($1 ?? "-") \($2.map { String($0) } ?? "-")") }
            observe.simulatorServices = { first("simulatorServices \($0) \($1 ?? "-")") }
            observe.accessibilitySettings = { first("accessibilitySettings \($0) \($1.rawValue)") }
            observe.reactNative = { first("reactNative \($0) \($1)") }
            observe.networkTraffic = { first("networkTraffic \($0)") }
            observe.biometricEnrollment = { first("biometricEnrollment \($0)") }
            observe.applications = { first("applications \($0)") }
            observe.regional = { first("regional \($0)") }
        }
        let cases: [([String], String)] = [
            (["perception", "--app", "dev.trail.Sample", "--interval-ms", "500"], "perception ios:one dev.trail.Sample 500"),
            (
                ["accessibilityTree", "--detail", "full", "--include", "keyboard,system", "--app", "dev.trail.Sample"],
                "accessibilityTree ios:one full dev.trail.Sample keyboard,system -"
            ),
            (["fold"], "fold ios:one"),
            (["performance", "--pid", "42"], "performance ios:one - 42"),
            (["simulatorServices", "--app", "dev.trail.Sample"], "simulatorServices ios:one dev.trail.Sample"),
            (["accessibilitySettings", "--mode", "fast"], "accessibilitySettings ios:one fast"),
            (["reactNative", "--app", "dev.trail.Sample"], "reactNative ios:one dev.trail.Sample"),
            (["networkTraffic"], "networkTraffic ios:one"),
            (["biometricEnrollment"], "biometricEnrollment ios:one"),
            (["applications"], "applications ios:one"),
            (["regional"], "regional ios:one"),
        ]
        for (arguments, expected) in cases {
            let capture = ObserveCapture()
            try await TrailCommand.execute(
                arguments: ["observe"] + arguments + ["--device", "ios:one", "--once"],
                environment: observeEnvironment(capture: capture, configure: configure)
            )
            #expect(capture.standardOutput == "\(arguments[0]) rev=1 unavailable [capability_unavailable]: not here\n")
            #expect(seen.all.last == expected)

            let json = ObserveCapture()
            try await TrailCommand.execute(
                arguments: ["observe"] + arguments + ["--device", "ios:one", "--once", "--json"],
                environment: observeEnvironment(capture: json, configure: configure)
            )
            let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
            let reading = try #require(object["value"] as? [String: Any])
            #expect(reading["state"] as? String == "unavailable")
            #expect((reading["error"] as? [String: Any])?["code"] as? String == "capability_unavailable")
        }
        #expect(seen.all.count == cases.count * 2)
    }

    @Test("Observing captures follows progress and completion for the same export")
    func captureExportProgress() async throws {
        let started = Date(timeIntervalSince1970: 100)
        let states = [CaptureExportStatus.Phase.rendering, .completed].map { phase in
            CaptureListResult(captures: [Capture(
                captureID: "clip", kind: .video, name: "Example", deviceID: nil, applicationID: nil,
                phase: .ready, createdAt: started, path: "/tmp/clip.trailcapture", foldable: false,
                preview: nil, image: nil, video: nil,
                exports: [.init(
                    exportID: "export-1", phase: phase, startedAt: started, progress: phase == .rendering ? 55 : 100
                )]
            )], metadata: observeMetadata)
        }
        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "captures"],
            environment: observeEnvironment(capture: text, configure: { observe in
                observe.captures = {
                    observeStream([.value(states[0], revision: 1), .value(states[1], revision: 2)])
                }
            })
        )
        #expect(text.standardOutput.split(separator: "\n").map(String.init) == [
            "captures rev=1 count=1 newest=clip video ready latestExport=export-1 rendering 55%",
            "captures rev=2 count=1 newest=clip video ready latestExport=export-1 completed",
        ])
    }

    @Test("applications, screenGate and captures print their values")
    func applicationsScreenGateAndCaptures() async throws {
        let seen = ObserveSeen()
        let configure: (inout TrailCommandObservationEnvironment) -> Void = { observe in
            observe.applications = { deviceID in
                seen.append("applications \(deviceID)")
                return observeStream([.value(.available(ApplicationList(
                    applications: [
                        InstalledApplication(applicationID: "dev.trail.Sample", name: "Sample", isSystem: false),
                        InstalledApplication(applicationID: "com.apple.Preferences", name: "Settings", isSystem: true),
                    ],
                    selectedApplicationID: "dev.trail.Sample",
                    metadata: observeMetadata
                )), revision: 3)])
            }
            observe.screenGate = { deviceID in
                seen.append("screenGate \(deviceID)")
                return observeStream([.value(ScreenGate(
                    protectedScreen: .available(ProtectedScreenResult(
                        deviceID: deviceID,
                        sessionID: "s1",
                        generation: 1,
                        protectedScreen: ProtectedScreen(kind: .lockScreen, credential: .pin),
                        metadata: observeMetadata
                    )),
                    deviceLock: .unavailable(TrailClientError(code: .deviceNotReady, message: "no Session")),
                    biometricPrompt: .available(BiometricPromptResult(
                        deviceID: deviceID,
                        sessionID: "s1",
                        generation: 1,
                        active: false,
                        modality: .face,
                        anchor: nil,
                        metadata: observeMetadata
                    ))
                ), revision: 7)])
            }
            observe.captures = {
                seen.append("captures")
                return observeStream([.value(CaptureListResult(captures: [], metadata: observeMetadata), revision: 2)])
            }
        }

        let text = ObserveCapture()
        for arguments in [["applications", "--device", "ios:one"], ["screenGate", "--device", "ios:one"], ["captures"]] {
            try await TrailCommand.execute(
                arguments: ["observe"] + arguments,
                environment: observeEnvironment(capture: text, configure: configure)
            )
        }
        #expect(text.standardOutput.split(separator: "\n").map(String.init) == [
            "applications rev=3 count=2 user=1 selected=dev.trail.Sample",
            "screenGate rev=7 protectedScreen=lockScreen lock=unavailable[device_not_ready] biometricPrompt=none",
            "captures rev=2 count=0",
        ])

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "screenGate", "--device", "ios:one", "--json", "--once"],
            environment: observeEnvironment(capture: json, configure: configure)
        )
        let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
        let gate = try #require(object["value"] as? [String: Any])
        #expect((gate["protectedScreen"] as? [String: Any])?["state"] as? String == "available")
        #expect((gate["deviceLock"] as? [String: Any])?["state"] as? String == "unavailable")
        #expect((gate["biometricPrompt"] as? [String: Any])?["state"] as? String == "available")
        #expect(seen.all == ["applications ios:one", "screenGate ios:one", "captures", "screenGate ios:one"])
    }

    @Test("toolsets prints the enabled toolsets and refuses --device")
    func toolsetsTopic() async throws {
        let configure: (inout TrailCommandObservationEnvironment) -> Void = { observe in
            observe.toolsets = {
                observeStream([.value(TrailToolsetSettings(enabled: [.basic, .logs, .device]), revision: 3)])
            }
        }
        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "toolsets", "--once"],
            environment: observeEnvironment(capture: text, configure: configure)
        )
        #expect(text.standardOutput == "toolsets rev=3 enabled=basic,device,logs\n")

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "toolsets", "--once", "--json"],
            environment: observeEnvironment(capture: json, configure: configure)
        )
        let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
        #expect(object["value"] != nil)

        let refused = ObserveCapture()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["observe", "toolsets", "--device", "ios:one", "--json"],
                environment: observeEnvironment(capture: refused, configure: configure)
            )
        }
    }

    @Test("commandLink prints where the terminal link points and refuses --device")
    func commandLinkTopic() async throws {
        let configure: (inout TrailCommandObservationEnvironment) -> Void = { observe in
            observe.commandLink = {
                observeStream([.value(CommandLinkState(
                    location: "/tmp/bin/trail",
                    state: .pointsHere,
                    target: "/Applications/Trail.app/Contents/MacOS/trail",
                    targetExists: true,
                    targetVersion: "1.2.0",
                    channel: .app,
                    message: nil
                ), revision: 5)])
            }
        }
        let text = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "commandLink", "--once"],
            environment: observeEnvironment(capture: text, configure: configure)
        )
        #expect(text.standardOutput == "commandLink rev=5 state=points_here target=/Applications/Trail.app/Contents/MacOS/trail version=1.2.0 channel=app\n")

        let json = ObserveCapture()
        try await TrailCommand.execute(
            arguments: ["observe", "commandLink", "--once", "--json"],
            environment: observeEnvironment(capture: json, configure: configure)
        )
        let object = try decodeObserveObject(json.standardOutput.trimmingCharacters(in: .newlines))
        let value = try #require(object["value"] as? [String: Any])
        #expect(value["state"] as? String == "points_here")
        #expect(value["targetExists"] as? Bool == true)
        #expect(value["channel"] as? String == "app")

        let refused = ObserveCapture()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["observe", "commandLink", "--device", "ios:one", "--json"],
                environment: observeEnvironment(capture: refused, configure: configure)
            )
        }
    }

    @Test("invalid combinations fail with typed errors before observing")
    func invalidInput() async throws {
        for (arguments, field) in [
            (["observe", "devices", "--device", "ios:one", "--json"], "device"),
            (["observe", "crashes", "--once", "--json"], "once"),
            (["observe", "screenReaderSpeech", "--once", "--json"], "once"),
            (["observe", "permissions", "--device", "ios:one", "--json"], "app"),
            (["observe", "devices", "--app", "dev.trail.Sample", "--json"], "app"),
            (["observe", "perception", "--device", "ios:one", "--json"], "app"),
            (["observe", "reactNative", "--device", "ios:one", "--json"], "app"),
            (["observe", "fold", "--app", "dev.trail.Sample", "--json"], "app"),
            (["observe", "captures", "--device", "ios:one", "--json"], "device"),
            (["observe", "perception", "--app", "dev.trail.Sample", "--interval-ms", "100", "--json"], "intervalMs"),
            (["observe", "fold", "--interval-ms", "500", "--json"], "intervalMs"),
            (["observe", "fold", "--detail", "full", "--json"], "detail"),
            (["observe", "perception", "--app", "dev.trail.Sample", "--include", "keyboard", "--json"], "include"),
            (["observe", "applications", "--pid", "12", "--json"], "pid"),
            (["observe", "performance", "--pid", "0", "--json"], "pid"),
            (["observe", "fold", "--mode", "fast", "--json"], "mode"),
        ] {
            let capture = ObserveCapture()
            let environment = observeEnvironment(capture: capture)
            do {
                try await TrailCommand.execute(arguments: arguments, environment: environment)
                Issue.record("Expected a failure: \(arguments.joined(separator: " "))")
            } catch {
                // `runCommand` printed the stable error envelope before returning ExitCode.failure.
            }
            let envelope = try decodeObserveObject(capture.standardOutput.trimmingCharacters(in: .newlines))
            let error = try #require(envelope["error"] as? [String: Any])
            #expect(error["code"] as? String == "invalid_argument")
            let details = try #require(error["details"] as? [[String: Any]])
            #expect(details.contains { $0["key"] as? String == "field" && $0["value"] as? String == field })
        }
    }

    @Test("a stream failure is reported like any command failure")
    func streamFailure() async throws {
        let capture = ObserveCapture()
        let environment = observeEnvironment(
            capture: capture,
            devices: {
                AsyncThrowingStream { $0.finish(throwing: TrailClientError(code: .daemonUnavailable, message: "gone")) }
            }
        )

        do {
            try await TrailCommand.execute(arguments: ["observe", "devices", "--json"], environment: environment)
            Issue.record("Expected a failure.")
        } catch {
            // The failure envelope is on standard output.
        }
        let envelope = try decodeObserveObject(capture.standardOutput.trimmingCharacters(in: .newlines))
        #expect(envelope["status"] as? String == "error")
        #expect(capture.standardError.contains("error [daemon_unavailable]"))
    }
}

// MARK: - Harness

private func observeEnvironment(
    capture: ObserveCapture,
    variables: [String: String] = [:],
    interruptAfter: Duration = .seconds(60),
    devices: @escaping @Sendable () -> AsyncThrowingStream<TrailObserved<DeviceList>, any Error> = {
        AsyncThrowingStream { $0.finish() }
    },
    sessions: @escaping @Sendable () -> AsyncThrowingStream<TrailObserved<[SessionSnapshot]>, any Error> = {
        AsyncThrowingStream { $0.finish() }
    },
    applicationContext: @escaping @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<ApplicationContextSnapshot>, any Error> = { _ in
            AsyncThrowingStream { $0.finish() }
        },
    crashes: @escaping @Sendable () -> AsyncThrowingStream<TrailObserved<CrashChange>, any Error> = {
        AsyncThrowingStream { $0.finish() }
    },
    permissions: @escaping @Sendable (String, String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<AppPermissionsResult>>, any Error> = { _, _ in
            AsyncThrowingStream { $0.finish() }
        },
    camera: @escaping @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<CameraRuntimeHealthResult>>, any Error> = { _ in
            AsyncThrowingStream { $0.finish() }
        },
    locationTrip: @escaping @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<LocationTripStatus>, any Error> = { _ in
            AsyncThrowingStream { $0.finish() }
        },
    deviceDrivers: @escaping @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<DeviceDrivers>, any Error> = { _ in
            AsyncThrowingStream { $0.finish() }
        },
    screenReader: @escaping @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenReaderStateResult>>, any Error> = { _ in
            AsyncThrowingStream { $0.finish() }
        },
    screenReaderSpeech: @escaping @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<ScreenReaderUtterance>, any Error> = { _ in
            AsyncThrowingStream { $0.finish() }
        },
    hostCameras: @escaping @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<HostCameraCatalogResult>>, any Error> = { _ in
            AsyncThrowingStream { $0.finish() }
        },
    screenGeometry: @escaping @Sendable (String)
        -> AsyncThrowingStream<TrailObserved<TrailObservedReading<ScreenInfo>>, any Error> = { _ in
            AsyncThrowingStream { $0.finish() }
        },
    configure: (inout TrailCommandObservationEnvironment) -> Void = { _ in }
) -> TrailCommandEnvironment {
    var observe = TrailCommandObservationEnvironment(
        devices: devices,
        sessions: sessions,
        applicationContext: applicationContext,
        crashes: crashes,
        permissions: permissions,
        camera: camera,
        locationTrip: locationTrip,
        deviceDrivers: deviceDrivers,
        screenReader: screenReader,
        screenReaderSpeech: screenReaderSpeech,
        hostCameras: hostCameras,
        screenGeometry: screenGeometry
    )
    configure(&observe)
    return TrailCommandEnvironment(
        variables: variables,
        daemonStatus: { .stopped },
        ensureDaemon: { throw observeUnexpected() },
        shutdownDaemon: { throw observeUnexpected() },
        devices: { throw observeUnexpected() },
        sessions: { throw observeUnexpected() },
        probeSession: { _ in throw observeUnexpected() },
        observe: observe,
        openSessionHold: { _ in throw observeUnexpected() },
        waitForInterrupt: {
            do {
                try await Task.sleep(for: interruptAfter)
            } catch {
                // Cancelled because the observation ended first.
            }
        },
        writeStandardOutput: { capture.appendStandardOutput($0) },
        writeStandardError: { capture.appendStandardError($0) }
    )
}

private func observeStream<Value: Sendable>(
    _ elements: [TrailObserved<Value>],
    keepOpen: Bool = false
) -> AsyncThrowingStream<TrailObserved<Value>, any Error> {
    AsyncThrowingStream { continuation in
        for element in elements { continuation.yield(element) }
        guard keepOpen else {
            continuation.finish()
            return
        }
        // Stays open like a live connection; cancelling the consumer ends it.
        let idle = Task {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                // Cancelled: the consumer is done.
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in idle.cancel() }
    }
}

private final class ObserveCapture: Sendable {
    private struct State: Sendable {
        var standardOutput = ""
        var standardError = ""
    }

    private let state = Mutex(State())

    var standardOutput: String { state.withLock { $0.standardOutput } }
    var standardError: String { state.withLock { $0.standardError } }

    func appendStandardOutput(_ value: String) {
        state.withLock { $0.standardOutput += value }
    }

    func appendStandardError(_ value: String) {
        state.withLock { $0.standardError += value }
    }
}

private final class ObserveSeen: Sendable {
    private let state = Mutex<[String]>([])
    var all: [String] { state.withLock { $0 } }
    func append(_ deviceID: String) { state.withLock { $0.append(deviceID) } }
}

private let observeMetadata = ResponseMetadata(protocolVersion: .current, correlationID: "corr-observe")

private func observeDevices(_ identifiers: [String]) -> DeviceList {
    DeviceList(
        devices: identifiers.map { identifier in
            DeviceDescriptor(
                deviceID: identifier,
                reference: identifier,
                platform: .ios,
                environment: .simulator,
                name: identifier,
                runtime: "iOS 27.2",
                observedState: .started,
                bootIdentity: "boot-\(identifier)",
                sessionReadiness: .ready,
                diagnostic: nil,
                observedMonotonicNanoseconds: 1
            )
        },
        diagnostics: [],
        metadata: observeMetadata
    )
}

private func observeSession(_ deviceID: String) -> SessionSnapshot {
    SessionSnapshot(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        daemonBootID: "daemon-test",
        generation: 1,
        bootIdentity: "boot-\(deviceID)",
        state: .ready,
        readiness: .ready,
        owners: [],
        claims: [],
        refcount: 0,
        health: .healthy,
        createdMonotonicNanoseconds: 100,
        idleSinceMonotonicNanoseconds: 101,
        lastFailure: nil,
        staleReleaseCount: 0
    )
}

private func observePermissions(
    _ deviceID: String,
    _ applicationID: String,
    status: PermissionStatus
) -> AppPermissionsResult {
    AppPermissionsResult(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        generation: 1,
        bundleID: applicationID,
        permissions: [
            AppPermission(
                kind: .camera,
                status: status,
                settableStatuses: [.notDetermined, .denied, .granted],
                nativeIdentifiers: ["kTCCServiceCamera"],
                impacts: [.notDetermined: .none, .denied: .none, .granted: .none]
            ),
        ],
        note: nil,
        metadata: observeMetadata
    )
}

private func observeCamera(_ deviceID: String) -> CameraRuntimeHealthResult {
    CameraRuntimeHealthResult(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        generation: 1,
        healthy: true,
        runtime: CameraRuntimeSnapshot(state: .off),
        metadata: observeMetadata
    )
}

private func observeScreenInfo(
    _ deviceID: String,
    width: Double,
    height: Double,
    orientation: ScreenOrientation
) -> ScreenInfo {
    ScreenInfo(
        deviceID: deviceID,
        geometry: ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: width, height: height),
            pixelSize: ScreenPixelSize(width: Int(width) * 3, height: Int(height) * 3),
            scale: 3,
            orientation: orientation
        ),
        sessionID: "session-\(deviceID)",
        generation: 1,
        capturedAtMonotonicNanoseconds: 1,
        metadata: observeMetadata
    )
}

private func observeHostCameras(_ deviceID: String) -> HostCameraCatalogResult {
    HostCameraCatalogResult(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        generation: 1,
        catalog: HostCameraCatalog(
            authorization: .authorized,
            devices: [
                HostCameraDevice(
                    id: "cam-1", name: "Built-in", kind: .builtIn, supported: true,
                    selected: true, isDefault: true, diagnostics: []
                )
            ],
            diagnostics: []
        ),
        metadata: observeMetadata
    )
}

private func observeTrip(_ deviceID: String, phase: LocationTripPhase) -> LocationTripStatus {
    LocationTripStatus(
        deviceID: deviceID,
        phase: phase,
        currentSegmentIndex: nil,
        currentCoordinates: nil,
        elapsedMilliseconds: 0,
        distanceMeters: 0,
        pathDistanceMeters: 0,
        remainingMeters: 0,
        fractionCompleted: 0,
        mode: nil,
        effectiveSpeedMetersPerSecond: nil,
        failureDescription: nil,
        metadata: observeMetadata
    )
}

private func observeContext(_ deviceID: String) -> ApplicationContextSnapshot {
    ApplicationContextSnapshot(
        deviceID: deviceID,
        sessionID: "session-\(deviceID)",
        sessionGeneration: 1,
        surface: .home,
        surfaceApplicationID: nil,
        selectedApplicationID: nil,
        applicationPresence: nil,
        observationGeneration: nil,
        observationSequence: nil,
        observedAtMonotonicNanoseconds: nil,
        health: .healthy,
        lastFailureCode: nil,
        metrics: ApplicationContextMetrics(
            eventCount: 0,
            pullCount: 0,
            recoveryCount: 0,
            ignoredObservationCount: 0
        ),
        metadata: observeMetadata
    )
}

private func decodeObserveObject(_ value: String) throws -> [String: Any] {
    let data = try #require(value.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func observeUnexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected observe CLI test operation.")
}

/// The client models have no public initializer: built from their own JSON.
private func observeScreenReaderState(_ deviceID: String, enabled: Bool) throws -> ScreenReaderStateResult {
    let metadata = try JSONEncoder().encode(ResponseMetadata(protocolVersion: .current, correlationID: "c"))
    let json = """
    {"deviceId":"\(deviceID)","sessionId":"s1","generation":1,"state":{"enabled":\(enabled),"reader":"voiceOver"},
     "metadata":\(String(decoding: metadata, as: UTF8.self))}
    """
    return try JSONDecoder().decode(ScreenReaderStateResult.self, from: Data(json.utf8))
}

private func observeUtterance(_ text: String, mark: UInt64) throws -> ScreenReaderUtterance {
    let json = #"{"text":"\#(text)","timestamp":0,"mark":\#(mark)}"#
    return try JSONDecoder().decode(ScreenReaderUtterance.self, from: Data(json.utf8))
}
