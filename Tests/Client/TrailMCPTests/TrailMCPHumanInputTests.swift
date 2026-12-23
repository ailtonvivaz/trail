import Foundation
import Logging
import MCP
import Testing
import TrailLogging
import TrailClient

@testable import TrailMCP

@Suite("TrailMCP human in the loop", .timeLimit(.minutes(1)))
struct TrailMCPHumanInputTests {
    private actor Recorder {
        private(set) var deleted: [[String]] = []
        private(set) var waitedOn: [String] = []
        private(set) var writes: [Bool] = []
        private var confirmedEffect = false
        private(set) var questions: [String] = []
        private(set) var adbRestarts = 0
        private(set) var forgotten: [String] = []
        private(set) var released: [String] = []
        private(set) var used: [String] = []
        private(set) var devicesDeleted: [String] = []
        private(set) var takenOver: [String] = []

        func delete(_ ids: [String]) { deleted.append(ids) }
        /// What the daemon does for a physical device: refuses an unconfirmed write until one confirmed call
        /// registered the effect for the Session. Returns whether it refuses.
        func write(confirmed: Bool, asks: Bool) -> Bool {
            writes.append(confirmed)
            if confirmed { confirmedEffect = true }
            return asks && !confirmedEffect
        }
        func restartADB() { adbRestarts += 1 }
        func forget(_ deviceID: String) { forgotten.append(deviceID) }
        func deleteDevice(_ deviceID: String) { devicesDeleted.append(deviceID) }
        func release(_ deviceID: String) { released.append(deviceID) }
        func use(_ deviceID: String) { used.append(deviceID) }
        func takeOver(_ deviceID: String) { takenOver.append(deviceID) }
        func wait(_ deviceID: String) { waitedOn.append(deviceID) }
        func ask(_ message: String) { questions.append(message) }
    }

    private static let metadata = TrailMCPConformanceFixtures.metadata

    @Test("the three irreversible tools take confirm; the others do not")
    func schemas() throws {
        let catalog = TrailMCPToolCatalog.current(
            client: FakeTrailMCPClient(),
            environmentDeviceID: nil,
            logger: TrailLogger(.mcp, "tests")
        )
        for definition in catalog {
            let schema = String(decoding: try JSONEncoder().encode(definition.tool.inputSchema), as: UTF8.self)
            let takesConfirm = schema.contains("\"confirm\"")
            #expect(
                takesConfirm == TrailMCPHumanInput.confirmArgumentTools.contains(definition.tool.name),
                "\(definition.tool.name)"
            )
        }
    }

    @Test("without elicitation an irreversible call answers confirmation_required until confirm: true")
    func confirmationRequired() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, elicitation: nil) { client in
            let refused = try await call(client, "delete_capture", ["captureIds": .array(["cap-1"])])
            #expect(refused.isError == true)
            #expect(text(refused).contains(#""code":"confirmation_required""#))
            #expect(text(refused).contains("Delete Capture cap-1 from the gallery"))
            #expect(await recorder.deleted.isEmpty)

            let done = try await call(
                client,
                "delete_capture",
                ["captureIds": .array(["cap-1"]), "confirm": true]
            )
            #expect(done.isError != true)
            #expect(await recorder.deleted == [["cap-1"]])
        }
    }

    @Test("Opening this Mac to another device needs the person's yes; what a test hears does not")
    func opensThisMac() {
        let gated: [(String, [String: Value])] = [
            ("set_network_sharing", ["operation": "enable"]),
            ("set_network_sharing", ["operation": "add_domain", "domain": "example.com"]),
            ("invite_network_sharing_device", [:]),
        ]
        for (tool, arguments) in gated {
            #expect(TrailMCPHumanInput.requiresConfirmation(toolName: tool, arguments: arguments), "\(tool)")
        }
        let free: [(String, [String: Value])] = [
            ("set_network_sharing", ["operation": "remove_domain", "domain": "example.com"]),
            ("set_network_sharing", ["operation": "remove_device", "sharingDeviceId": "share-1"]),
            ("set_microphone", ["source": "host"]),
        ]
        for (tool, arguments) in free {
            #expect(!TrailMCPHumanInput.requiresConfirmation(toolName: tool, arguments: arguments), "\(tool)")
        }
    }

    @Test("Allowing a waiting device names it, with the call's code and never the daemon's")
    func allowNamesTheDevice() async throws {
        try await withServer(recorder: Recorder(), elicitation: nil) { client in
            let refused = try await call(
                client, "pair_remote_client", ["operation": "allow", "requestId": "r1", "code": "123456"]
            )
            #expect(refused.isError == true)
            for told in ["calls itself", "AdaPhone", "iPhone18,1", "from 192.0.2.30", "code 123456"] {
                #expect(text(refused).contains(told), "\(told)")
            }
            #expect(!text(refused).contains("654321"))

            let unknown = try await call(
                client, "pair_remote_client", ["operation": "allow", "requestId": "r9", "code": "123456"]
            )
            #expect(text(unknown).contains("Let the device of request r9"))
        }
    }

    @Test("Sharing the network names the domains that open: the call's own, or the ones saved")
    func sharingNamesTheDomains() async throws {
        let saved = "open intranet.example.com, *.dev.example.com through this Mac's network and VPN"
        let calls: [(tool: String, arguments: [String: Value], opens: String)] = [
            ("set_network_sharing", ["operation": "enable"], saved),
            ("invite_network_sharing_device", [:], saved),
            (
                "set_network_sharing", ["operation": "add_domain", "domain": "new.example.com"],
                "open new.example.com through this Mac's network and VPN"
            ),
        ]
        try await withServer(recorder: Recorder(), elicitation: nil) { client in
            for (tool, arguments, opens) in calls {
                let refused = try await call(client, tool, arguments)
                #expect(refused.isError == true)
                #expect(text(refused).contains(opens), "\(tool) \(arguments)")
            }
        }
    }

    @Test("A device's own text is one short line without hidden or reordering characters")
    func deviceTextIsPlain() {
        #expect(TrailMCPHumanInput.toldByDevice("A\u{202E}d\u{061C}a\n\"\u{FEFF}") == "Ada")
        #expect(TrailMCPHumanInput.toldByDevice(String(repeating: "a", count: 80)).count == 64)
    }

    private static let networkWithSavedDomains = TrailNetworkSharingStatus(
        enabled: false, listening: false, port: 7412, addresses: [],
        domains: ["intranet.example.com", "*.dev.example.com"], devices: []
    )

    private static let remoteAccessWithAWaitingDevice = TrailRemoteAccessStatus(
        enabled: true,
        listening: true,
        port: 7411,
        addresses: ["192.0.2.20"],
        daemonID: "d1",
        fingerprint: "ab",
        pairingSession: nil,
        pendingRequests: [
            TrailRemotePairingRequest(
                requestID: "r1",
                deviceName: "Ada\u{202E}\"\nPhone",
                deviceModel: "iPhone18,1",
                confirmationCode: "654321",
                requestedAt: Date(timeIntervalSince1970: 1_800_000_000),
                kind: .nearby,
                origin: "192.0.2.30"
            ),
        ],
        clients: [],
        recentDirectPairings: [],
        nearbyPairing: TrailRemoteNearbyPairingState(accepting: true, approverPresent: true)
    )

    @Test("forget_device is destructive and forgets nothing until confirm: true")
    func deviceForgetNeedsConfirmation() async throws {
        let definition = try #require(
            TrailMCPToolCatalog.current(
                client: FakeTrailMCPClient(),
                environmentDeviceID: nil,
                logger: TrailLogger(.mcp, "tests")
            ).first { $0.tool.name == "forget_device" }
        )
        #expect(definition.tool.annotations.destructiveHint == true)
        #expect(definition.tool.annotations.readOnlyHint == false)

        let recorder = Recorder()
        try await withServer(recorder: recorder, elicitation: nil) { client in
            let refused = try await call(client, "forget_device", ["deviceId": "ios-device:0001"])
            #expect(refused.isError == true)
            #expect(text(refused).contains(#""code":"confirmation_required""#))
            #expect(text(refused).contains("Forget ios-device:0001"))
            #expect(await recorder.forgotten.isEmpty)

            let done = try await call(
                client,
                "forget_device",
                ["deviceId": "ios-device:0001", "confirm": true]
            )
            #expect(done.isError != true)
            #expect(done.structuredContent?.objectValue?["deviceID"] == "ios-device:0001")
            #expect(await recorder.forgotten == ["ios-device:0001"])
        }
    }

    @Test("delete_device is destructive and deletes nothing until confirm: true")
    func deviceDeleteNeedsConfirmation() async throws {
        let definition = try #require(
            TrailMCPToolCatalog.current(
                client: FakeTrailMCPClient(),
                environmentDeviceID: nil,
                logger: TrailLogger(.mcp, "tests")
            ).first { $0.tool.name == "delete_device" }
        )
        #expect(definition.tool.annotations.destructiveHint == true)
        #expect(definition.tool.annotations.readOnlyHint == false)

        let recorder = Recorder()
        try await withServer(recorder: recorder, elicitation: nil) { client in
            let refused = try await call(client, "delete_device", ["deviceId": "ios-simulator:SIM-1"])
            #expect(refused.isError == true)
            #expect(text(refused).contains(#""code":"confirmation_required""#))
            #expect(text(refused).contains("Delete ios-simulator:SIM-1"))
            #expect(await recorder.devicesDeleted.isEmpty)

            let done = try await call(
                client,
                "delete_device",
                ["deviceId": "ios-simulator:SIM-1", "confirm": true]
            )
            #expect(done.isError != true)
            #expect(done.structuredContent?.objectValue?["deviceID"] == "ios-simulator:SIM-1")
            #expect(await recorder.devicesDeleted == ["ios-simulator:SIM-1"])
        }
    }

    @Test("release_device and take_over_device confirm; use_device runs without a yes")
    func deviceUseConfirmsInterruptingOperations() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, elicitation: nil) { client in
            let used = try await call(client, "use_device", ["deviceId": "ios-device:0001"])
            #expect(used.isError != true)
            #expect(await recorder.used == ["ios-device:0001"])

            for (tool, operation) in [("release_device", "release"), ("take_over_device", "take_over")] {
                let refused = try await call(
                    client,
                    tool,
                    ["deviceId": "ios-device:0001"]
                )
                #expect(refused.isError == true, "\(operation)")
                #expect(text(refused).contains(#""code":"confirmation_required""#), "\(operation)")
                #expect(!text(refused).contains("cannot be undone"), "\(operation)")
            }
            #expect(await recorder.released.isEmpty)
            #expect(await recorder.takenOver.isEmpty)

            let released = try await call(
                client,
                "release_device",
                ["deviceId": "ios-device:0001", "confirm": true]
            )
            #expect(released.isError != true)
            #expect(await recorder.released == ["ios-device:0001"])

            let tookOver = try await call(
                client,
                "take_over_device",
                ["deviceId": "ios-device:0001", "confirm": true]
            )
            #expect(tookOver.isError != true)
            #expect(await recorder.takenOver == ["ios-device:0001"])

            // `use` accepts a confirm it does not need: it is the client's word, never an argument.
            let usedAgain = try await call(
                client,
                "use_device",
                ["deviceId": "ios-device:0001", "confirm": true]
            )
            #expect(usedAgain.isError != true)
        }
    }

    @Test("release_device asks the user when the client can, and a no leaves the device alone")
    func deviceUseReleaseElicited() async throws {
        for answer in [true, false] {
            let recorder = Recorder()
            try await withServer(recorder: recorder, elicitation: { parameters in
                if case let .form(form) = parameters { await recorder.ask(form.message) }
                return .init(action: .accept, content: ["confirm": .bool(answer)])
            }) { client in
                _ = try await call(client, "release_device", ["deviceId": "ios-device:0001"])
                #expect(await recorder.questions.first?.contains("Stop using ios-device:0001") == true)
                #expect(await recorder.released == (answer ? ["ios-device:0001"] : []))
            }
        }
    }

    @Test("restart_adb_server restarts nothing until confirm: true, and says what it does instead of cannot be undone")
    func adbServerRestartNeedsConfirmation() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, elicitation: nil) { client in
            let refused = try await call(client, "restart_adb_server", [:])
            #expect(refused.isError == true)
            #expect(text(refused).contains(#""code":"confirmation_required""#))
            #expect(text(refused).contains(ADBServerRestartNotice.warning))
            #expect(!text(refused).contains("cannot be undone"))
            #expect(await recorder.adbRestarts == 0)

            let done = try await call(client, "restart_adb_server", ["confirm": true])
            #expect(done.isError != true)
            #expect(done.structuredContent?.objectValue?["restarted"] == true)
            #expect(await recorder.adbRestarts == 1)
        }
    }

    @Test("restart_adb_server asks the user with the warning when the client can")
    func adbServerRestartElicited() async throws {
        for answer in [true, false] {
            let recorder = Recorder()
            try await withServer(recorder: recorder, elicitation: { parameters in
                if case let .form(form) = parameters { await recorder.ask(form.message) }
                return .init(action: .accept, content: ["confirm": .bool(answer)])
            }) { client in
                _ = try await call(client, "restart_adb_server", [:])
                let questions = await recorder.questions
                #expect(questions.count == 1)
                #expect(questions.first?.contains(ADBServerRestartNotice.warning) == true)
                #expect(await recorder.adbRestarts == (answer ? 1 : 0))
            }
        }
    }

    @Test("with elicitation the user decides: yes runs it, no leaves everything as it was")
    func elicitedConfirmation() async throws {
        for (answer, runs) in [(true, true), (false, false)] {
            let recorder = Recorder()
            try await withServer(recorder: recorder, elicitation: { parameters in
                if case let .form(form) = parameters { await recorder.ask(form.message) }
                return .init(action: .accept, content: ["confirm": .bool(answer)])
            }) { client in
                let result = try await call(client, "delete_capture", ["captureIds": .array(["a", "b"])])
                #expect(await recorder.questions == ["Delete 2 Captures from the gallery. This cannot be undone."])
                #expect(await recorder.deleted == (runs ? [["a", "b"]] : []))
                #expect((result.isError == true) == !runs)
                if !runs { #expect(text(result).contains(#""code":"confirmation_declined""#)) }
                if runs {
                    let decision = result.structuredContent?.objectValue?[TrailMCPHumanInput.userDecisionKey]?.stringValue
                    #expect(decision?.hasPrefix("The user confirmed this in the client") == true)
                }
            }
        }
    }

    @Test("an ambiguous device is asked once and the call runs again on the chosen one")
    func chosenDevice() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, devices: ["ios:one", "ios:two"], elicitation: { parameters in
            if case let .form(form) = parameters { await recorder.ask(form.message) }
            return .init(action: .accept, content: ["deviceId": .string("ios:two")])
        }) { client in
            let result = try await call(
                client,
                "wait_for_settled",
                ["applicationId": .string("com.example")]
            )
            #expect(await recorder.waitedOn == ["@started", "ios:two"])
            let note = "The user chose Phone ios:two (ios simulator, ref-ios:two) in the client; pass deviceId \"ios:two\" next time."
            // The chosen device's wait times out: the decision rides inside the failure's JSON.
            let payload = try errorPayload(result)
            #expect(payload.code == "timeout")
            #expect(payload.userDecision == note)
            #expect(await recorder.questions.count == 1)
        }
    }

    @Test("without elicitation an ambiguous device says how to name one")
    func ambiguousGuidance() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, devices: ["ios:one", "ios:two"], elicitation: nil) { client in
            let result = try await call(
                client,
                "wait_for_settled",
                ["applicationId": .string("com.example")]
            )
            #expect(result.isError == true)
            #expect(text(result).contains("list_devices"))
            #expect(await recorder.waitedOn == ["@started"])
        }
    }

    // MARK: Nobody there to answer

    @Test("a question nobody answers runs nothing and sends the agent on; confirm: true still runs it later")
    func unansweredConfirmation() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, nobodyAnswers: true, elicitation: nil) { client in
            let unanswered = try await errorPayload(
                call(client, "delete_capture", ["captureIds": .array(["cap-1"])])
            )
            #expect(unanswered.code == "confirmation_unanswered")
            #expect(unanswered.message.contains("Go on with what does not need it"))
            #expect(await recorder.deleted.isEmpty)

            let done = try await call(
                client,
                "delete_capture",
                ["captureIds": .array(["cap-1"]), "confirm": true]
            )
            #expect(done.isError != true)
            #expect(await recorder.deleted == [["cap-1"]])
        }
    }

    @Test(
        "closing the question without choosing is no answer; declining it is a no",
        arguments: [(.cancel, "confirmation_unanswered"), (.decline, "confirmation_declined")]
            as [(CreateElicitation.Result.Action, String)]
    )
    func closedQuestion(action: CreateElicitation.Result.Action, code: String) async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, elicitation: { _ in .init(action: action) }) { client in
            let refused = try await errorPayload(
                call(client, "delete_capture", ["captureIds": .array(["cap-1"])])
            )
            #expect(refused.code == code)
            #expect(await recorder.deleted.isEmpty)
        }
    }

    @Test("the daemon's question, when nobody answers, runs nothing either")
    func unansweredDaemonConfirmation() async throws {
        let recorder = Recorder()
        try await withServer(
            recorder: recorder, daemonAsksConfirmation: true, nobodyAnswers: true, elicitation: nil
        ) { client in
            let refused = try await errorPayload(call(client, "set_clipboard", Self.clipboardWrite))
            #expect(refused.code == "confirmation_unanswered")
            // The daemon's sentence keeps a single period inside the text around it.
            #expect(refused.message.hasPrefix(
                "The user did not answer: Writes the device clipboard. Nothing was changed."
            ))
            #expect(await recorder.writes == [false])
        }
    }

    @Test("when nobody chooses the device, the agent reads how to name one")
    func unansweredDeviceChoice() async throws {
        let recorder = Recorder()
        try await withServer(
            recorder: recorder, devices: ["ios:one", "ios:two"], nobodyAnswers: true, elicitation: nil
        ) { client in
            let result = try await call(
                client,
                "wait_for_settled",
                ["applicationId": .string("com.example")]
            )
            #expect(result.isError == true)
            #expect(text(result).contains("list_devices"))
            #expect(await recorder.waitedOn == ["@started"])
        }
    }

    @Test("every question says how long it waits")
    func limitNote() {
        #expect(TrailMCPHumanInput.limitNote == "Without an answer in 2 minutes, nothing runs.")
    }

    // MARK: What the daemon asks

    private static let daemonSummary = "Writes the device clipboard."

    private static let locationSummary = "Simulates the device location."

    private static let erasureSummary = "Erases the data of com.example.app on this device."

    @Test("erasing app data asks nothing on a simulator and once, in the daemon's words, on a physical device")
    func eraseAppConfirmation() async throws {
        for physical in [false, true] {
            let recorder = Recorder()
            try await withServer(recorder: recorder, daemonAsksConfirmation: physical, elicitation: { parameters in
                if case let .form(form) = parameters { await recorder.ask(form.message) }
                return .init(action: .accept, content: ["confirm": .bool(true)])
            }) { client in
                let result = try await call(
                    client,
                    "erase_app",
                    ["operation": "clear_data", "applicationId": "com.example.app"]
                )
                #expect(result.isError != true)
                #expect(await recorder.questions == (physical ? [Self.erasureSummary] : []))
                #expect(await recorder.writes == (physical ? [false, true] : [false]))
            }
        }
    }

    private static let clipboardWrite: [String: Value] = [
        "operation": .string("write"),
        "text": .string("hello"),
    ]

    @Test("the daemon's confirmation_required is asked with its summary and the call repeats confirmed")
    func daemonConfirmation() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, daemonAsksConfirmation: true, elicitation: { parameters in
            if case let .form(form) = parameters { await recorder.ask(form.message) }
            return .init(action: .accept, content: ["confirm": .bool(true)])
        }) { client in
            let first = try await call(client, "set_clipboard", Self.clipboardWrite)
            #expect(first.isError != true)
            #expect(await recorder.questions == [Self.daemonSummary])
            // Refused unconfirmed, then repeated inside the confirmation (header Trail-Confirm).
            #expect(await recorder.writes == [false, true])

            // The daemon remembers the effect for the Session: no second ask, no second refusal, and the
            // repeat goes out without the header (the MCP keeps no confirmation of its own).
            let second = try await call(client, "set_clipboard", Self.clipboardWrite)
            #expect(second.isError != true)
            #expect(await recorder.questions == [Self.daemonSummary])
            #expect(await recorder.writes == [false, true, false])
        }
    }

    @Test("confirm: true from the agent reaches the daemon call as confirmed and is not a tool argument")
    func daemonConfirmationFromArgument() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, daemonAsksConfirmation: true, elicitation: nil) { client in
            var arguments = Self.clipboardWrite
            arguments["confirm"] = true
            let result = try await call(client, "set_clipboard", arguments)
            #expect(result.isError != true)
            #expect(await recorder.writes == [true])
        }
    }

    @Test("a user who says no leaves the daemon's refusal unanswered and nothing runs again")
    func daemonConfirmationDeclined() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, daemonAsksConfirmation: true, elicitation: { _ in
            .init(action: .accept, content: ["confirm": .bool(false)])
        }) { client in
            let result = try await call(client, "set_clipboard", Self.clipboardWrite)
            #expect(text(result).contains(#""code":"confirmation_declined""#))
            #expect(await recorder.writes == [false])
        }
    }

    @Test("without elicitation the daemon's confirmation_required reaches the agent with its summary")
    func daemonConfirmationWithoutElicitation() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, daemonAsksConfirmation: true, elicitation: nil) { client in
            let result = try await call(client, "set_clipboard", Self.clipboardWrite)
            #expect(result.isError == true)
            #expect(text(result).contains(#""code":"confirmation_required""#))
            #expect(text(result).contains("confirm: true"))
            #expect(await recorder.writes == [false])
        }
    }

    @Test("set_location set takes the daemon's confirmation_required through the same ask and repeats confirmed")
    func locationAsksConfirmationOnRefusal() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, daemonAsksConfirmation: true, elicitation: { parameters in
            if case let .form(form) = parameters { await recorder.ask(form.message) }
            return .init(action: .accept, content: ["confirm": .bool(true)])
        }) { client in
            let result = try await call(
                client,
                "set_location",
                ["operation": .string("set"), "latitude": .double(-23.55), "longitude": .double(-46.63)]
            )
            #expect(result.isError != true)
            #expect(await recorder.questions == [Self.locationSummary])
            #expect(await recorder.writes == [false, true])
        }
    }

    @Test("Scenario confirmation applies to the same file contents and resolved device")
    func scenarioConfirmation() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".trail")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let recorder = Recorder()
        try await withServer(recorder: recorder, elicitation: { _ in
            try "changed".write(to: file, atomically: true, encoding: .utf8)
            return .init(action: .accept, content: ["confirm": .bool(true)])
        }) { client in
            _ = try await call(client, "run_scenario", ["path": .string(file.path), "deviceId": .string("ios")])
            #expect(await recorder.questions == ["original", "original"])
            #expect(await recorder.writes == [false, true])
            #expect(await recorder.used.last == "ios-simulator:one")
        }
    }

    @Test("Scenario confirmation cannot be reused without a canonical device ID")
    func invalidScenarioDevice() {
        for id in [nil, "ios", "@started", "ios-simulator:", "ios-simulator:one two"] {
            let error = TrailClientError(
                code: .confirmationRequired, message: "Confirm data erasure.",
                details: id.map { [.init(key: "deviceId", value: $0)] } ?? []
            )
            #expect(throws: TrailClientError.self) { try ScenarioTool.confirmedDevice(error) }
        }
    }

    @Test("Declining a Scenario leaves the plan unconfirmed")
    func declinedScenario() async throws {
        let recorder = Recorder()
        try await withServer(recorder: recorder, elicitation: { _ in .init(action: .decline) }) { client in
            let result = try await call(client, "run_scenario", ["source": .string("original")])
            #expect(result.isError == true)
            #expect(await recorder.writes == [false])
        }
    }

    // MARK: Harness

    private func withServer(
        recorder: Recorder,
        devices: [String] = ["ios:one"],
        daemonAsksConfirmation: Bool = false,
        nobodyAnswers: Bool = false,
        elicitation: (@Sendable (CreateElicitation.Parameters) async throws -> CreateElicitation.Result)?,
        operation: (Client) async throws -> Void
    ) async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        let metadata = Self.metadata
        handlers.remoteAccess = { _ in Self.remoteAccessWithAWaitingDevice }
        handlers.networkSharing = { Self.networkWithSavedDomains }
        handlers.validateScenario = { _, _ in
            try JSONDecoder().decode(TrailScenarioValidation.self, from: Data(#"""
            {"valid":true,"diagnostics":[],"summary":{"name":"Example","app":"com.example.app","steps":1,"variables":[]}}
            """#.utf8))
        }
        handlers.startScenarioRun = { device, source in
            await recorder.ask(source)
            await recorder.use(device)
            if await recorder.write(confirmed: TrailCallConfirmation.isConfirmed, asks: true) {
                throw TrailClientError(code: .confirmationRequired, message: "Confirm data erasure.", details: [
                    .init(key: "deviceId", value: "ios-simulator:one"),
                    .init(key: "scope", value: "everyCall"),
                ])
            }
            return try JSONDecoder().decode(TrailScenarioRunStart.self, from: Data(#"{"diagnostics":[]}"#.utf8))
        }
        handlers.deleteCaptures = { ids in
            await recorder.delete(ids)
            return CaptureDeleteResult(deleted: ids, metadata: metadata)
        }
        handlers.restartADBServer = { await recorder.restartADB() }
        handlers.forgetDevice = { deviceID in
            await recorder.forget(deviceID)
            return DeviceForgetReceipt(deviceID: deviceID, metadata: metadata)
        }
        handlers.deleteDevice = { deviceID in
            await recorder.deleteDevice(deviceID)
            return DeviceDeleteReceipt(deviceID: deviceID, metadata: metadata)
        }
        handlers.useDevice = { deviceID in
            await recorder.use(deviceID)
            return DeviceUseReceipt(
                deviceID: deviceID,
                usage: DeviceUsage(state: .inUse, requested: true),
                metadata: metadata
            )
        }
        handlers.releaseDevice = { deviceID in
            await recorder.release(deviceID)
            return DeviceUseReleaseReceipt(deviceID: deviceID, released: true, metadata: metadata)
        }
        handlers.takeOverDevice = { deviceID in
            await recorder.takeOver(deviceID)
            return DeviceTakeOverReceipt(deviceID: deviceID, previousHolder: nil, metadata: metadata)
        }
        handlers.devices = {
            DeviceList(
                devices: devices.map { id in
                    DeviceDescriptor(
                        deviceID: id,
                        reference: "ref-\(id)",
                        platform: .ios,
                        environment: .simulator,
                        name: "Phone \(id)",
                        runtime: "iOS",
                        observedState: .started,
                        bootIdentity: nil,
                        sessionReadiness: .ready,
                        diagnostic: nil,
                        observedMonotonicNanoseconds: 1
                    )
                },
                diagnostics: [],
                metadata: metadata
            )
        }
        handlers.writeClipboard = { _, _ in
            let refused = await recorder.write(
                confirmed: TrailCallConfirmation.isConfirmed,
                asks: daemonAsksConfirmation
            )
            if refused { throw Self.refusal(effect: "clipboard.write", summary: Self.daemonSummary) }
            return ClipboardWriteResult(
                deviceID: "@started",
                sessionID: "session-human",
                generation: 1,
                byteCount: 5,
                metadata: metadata
            )
        }
        handlers.setLocation = { deviceID, latitude, longitude, _ in
            let refused = await recorder.write(
                confirmed: TrailCallConfirmation.isConfirmed,
                asks: daemonAsksConfirmation
            )
            if refused { throw Self.refusal(effect: "location.simulate", summary: Self.locationSummary) }
            return LocationMutationResult(
                deviceID: deviceID,
                sessionID: "session-human",
                generation: 1,
                mutation: .set,
                coordinates: try LocationCoordinates(latitude: latitude, longitude: longitude),
                metadata: metadata
            )
        }
        handlers.applicationOperation = { deviceID, operation in
            let refused = await recorder.write(
                confirmed: TrailCallConfirmation.isConfirmed,
                asks: daemonAsksConfirmation
            )
            if refused { throw Self.refusal(effect: "app.reset", summary: Self.erasureSummary) }
            return ApplicationOperationReceipt(
                operation: operation,
                deviceID: deviceID,
                applicationID: "com.example.app",
                selectedApplicationID: nil,
                sessionID: "session-human",
                generation: 1,
                sequence: 1,
                metadata: metadata
            )
        }
        handlers.waitForSynchronization = { deviceID, _, _, _, _ in
            await recorder.wait(deviceID)
            if deviceID == "@started", devices.count > 1 {
                throw TrailClientError(code: .deviceAmbiguous, message: "More than one device.")
            }
            throw TrailClientError(code: .timeout, message: "The screen did not settle.")
        }

        let transports = await InMemoryTransport.createConnectedPair()
        let server = TrailMCPServer(
            client: FakeTrailMCPClient(handlers: handlers),
            environmentDeviceID: nil,
            questionLimit: nobodyAnswers ? .zero : TrailMCPServer.defaultQuestionLimit
        )
        let client = Client(
            name: "trail-human-tests",
            version: "test",
            capabilities: .init(elicitation: elicitation != nil || nobodyAnswers ? .init() : nil),
            configuration: .strict
        )
        let transport: any Transport = nobodyAnswers
            ? UnseenQuestionsTransport(transports.client)
            : transports.client
        if let elicitation {
            await client.withMethodHandler(CreateElicitation.self, handler: elicitation)
        }
        try await server.start(transport: transports.server)
        do {
            _ = try await client.connect(transport: transport)
            try await operation(client)
        } catch {
            await client.disconnect()
            await server.stop()
            throw error
        }
        await client.disconnect()
        await server.stop()
    }

    /// The daemon's answer to an effect it asks the person for, once per Session.
    private static func refusal(effect: String, summary: String) -> TrailClientError {
        TrailClientError(
            code: .confirmationRequired,
            message: "Confirmation is required.",
            details: [
                .init(key: "effect", value: effect),
                .init(key: "scope", value: "session"),
                .init(key: "summary", value: summary),
            ]
        )
    }

    private func call(_ client: Client, _ name: String, _ arguments: [String: Value]) async throws -> CallTool.Result {
        let context: RequestContext<CallTool.Result> = try await client.send(
            CallTool.request(.init(name: name, arguments: arguments))
        )
        return try await context.value
    }

    private func text(_ result: CallTool.Result) -> String {
        result.content.compactMap { content -> String? in
            if case let .text(text, _, _) = content { return text }
            return nil
        }.joined(separator: "\n")
    }
}

/// The transport of a client whose person is away: questions arrive and nobody sees them. The SDK's client
/// answers a question inside its reading loop, so a handler that waited would hold the call's reply too.
private actor UnseenQuestionsTransport: Transport {
    nonisolated let logger: Logging.Logger
    private let base: InMemoryTransport

    init(_ base: InMemoryTransport) {
        self.base = base
        logger = base.logger
    }

    func connect() async throws { try await base.connect() }

    func disconnect() async { await base.disconnect() }

    func send(_ data: Data) async throws { try await base.send(data) }

    func receive() -> AsyncThrowingStream<Data, any Error> {
        let (messages, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let question = Data(CreateElicitation.name.utf8)
        let base = self.base
        Task {
            do {
                for try await data in await base.receive() where data.range(of: question) == nil {
                    continuation.yield(data)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        return messages
    }
}
