import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI R3 Input")
struct TrailInputCommandTests {
    @Test("Physical tap uses the shared device precedence and prints receipt provenance")
    func physicalTap() async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "tap", "--at", "0.25,0.75", "--device", "ios:explicit",
            ],
            environment: backend.environment(capture: capture)
        )

        #expect(backend.calls == ["input:ios:explicit"])
        let action = try #require(backend.action)
        guard case let .physical(.tap(point)) = action else {
            Issue.record("Expected a physical tap")
            return
        }
        let expectedPoint = try NormalizedPoint(x: 0.25, y: 0.75)
        #expect(point == expectedPoint)
        // Brief by default: the verdict alone, no ids.
        #expect(capture.stdout == "tap performed\n")
        #expect(capture.stderr.isEmpty)
    }

    @Test("A tap that waits prints the verdict and the screen exactly as `trail snapshot` does")
    func tapWithWaitPrintsVerdictAndScreen() async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "tap", "--at", "0.5,0.5", "--device", "ios:explicit",
                "--completion", "change", "--app", "app.example",
            ],
            environment: backend.environment(capture: capture)
        )

        #expect(capture.stdout == """
            tap performed · changed
            app.example
            e0 application

            """)
        for removed in ["Session:", "Sequence:", "Action ID:", "Resolution:", "Synchronization:"] {
            #expect(!capture.stdout.contains(removed))
        }
        // The same lines `trail snapshot` prints for this snapshot.
        let snapshot = try #require(backend.lastReceiptSnapshot)
        #expect(capture.stdout.hasSuffix(PerceptionCompactRenderer.text(snapshot) + "\n"))
    }

    @Test("A tap that waits answers --json with the ActionBrief as data")
    func tapWithWaitJSONIsTheBrief() async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "tap", "--at", "0.5,0.5", "--device", "ios:explicit",
                "--completion", "change", "--app", "app.example", "--json",
            ],
            environment: backend.environment(capture: capture)
        )

        let envelope = try decodeInputJSON(capture.stdout)
        #expect(envelope["schemaVersion"] as? Int == 1)
        #expect(envelope["command"] as? String == "tap")
        #expect(envelope["status"] as? String == "success")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(Set(data.keys) == ["outcome", "changed", "terminal", "screen"])
        #expect(data["outcome"] as? String == "performed")
        #expect(data["terminal"] as? String == "changed")
        let screen = try #require(data["screen"] as? [String: Any])
        #expect(screen["app"] as? String == "app.example")
    }

    @Test("--detail is not an accepted option")
    func detailIsRefused() async {
        await expectInputFailure(
            arguments: ["tap", "--at", "0.5,0.5", "--device", "ios:explicit", "--detail", "full"],
            environment: InputCommandBackend().environment(capture: InputCommandCapture())
        )
    }

    @Test("Element type reads exact UTF-8 stdin and emits one stable JSON receipt")
    func elementTypeFromStandardInput() async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend(stdin: Data("Trail 👣\n".utf8))

        try await TrailCommand.execute(
            arguments: [
                "type", "--stdin", "--app", "app.example",
                "--id", "email", "--role", "textField", "--json",
            ],
            environment: backend.environment(capture: capture)
        )

        let action = try #require(backend.action)
        guard case let .element(.type(application, query, text)) = action else {
            Issue.record("Expected element type")
            return
        }
        #expect(application == .identifier("app.example"))
        #expect(query.accessibilityIdentifier == "email")
        #expect(query.role == .textField)
        #expect(text == "Trail 👣\n")

        let envelope = try decodeInputJSON(capture.stdout)
        #expect(envelope["schemaVersion"] as? Int == 1)
        #expect(envelope["command"] as? String == "type")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(data["outcome"] as? String == "performed")
        #expect(data["actionId"] == nil)
        #expect(capture.stdout.split(separator: "\n").count == 1)
    }

    @Test("Fill replaces the value and prints what the field reads")
    func elementFill() async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()

        try await TrailCommand.execute(
            arguments: ["fill", "GRU", "--id", "city", "--app", "app.example"],
            environment: backend.environment(capture: capture)
        )

        let action = try #require(backend.action)
        guard case let .element(.fill(application, query, text)) = action else {
            Issue.record("Expected element fill")
            return
        }
        #expect(application == .identifier("app.example"))
        #expect(query.accessibilityIdentifier == "city")
        #expect(text == "GRU")
        #expect(capture.stdout == "fill performed · field matched\n")
    }

    @Test("Clear is a fill with no text, and fill accepts empty stdin as a clear")
    func elementClear() async throws {
        let clearBackend = InputCommandBackend()
        try await TrailCommand.execute(
            arguments: ["clear-text", "--id", "city", "--json"],
            environment: clearBackend.environment(capture: InputCommandCapture())
        )
        #expect(clearBackend.action == .element(.fill(
            application: .foreground,
            query: try ElementQuery(accessibilityIdentifier: "city"),
            text: ""
        )))

        let capture = InputCommandCapture()
        let stdinBackend = InputCommandBackend(stdin: Data())
        try await TrailCommand.execute(
            arguments: ["fill", "--stdin", "--id", "city", "--json"],
            environment: stdinBackend.environment(capture: capture)
        )
        #expect(stdinBackend.action == clearBackend.action)
        let envelope = try decodeInputJSON(capture.stdout)
        #expect(envelope["command"] as? String == "fill")
        let data = try #require(envelope["data"] as? [String: Any])
        let verification = try #require(data["fill"] as? [String: Any])
        #expect(verification["outcome"] as? String == "matched")
    }

    @Test("With --stdin the only argument names the element", arguments: ["type", "fill"])
    func standardInputWithElementArgument(command: String) async throws {
        let backend = InputCommandBackend(stdin: Data("ada@example.com".utf8))
        try await TrailCommand.execute(
            arguments: [command, "--stdin", "Email", "--role", "textField"],
            environment: backend.environment(capture: InputCommandCapture())
        )
        let query = try ElementQuery(value: "Email", role: .textField)
        let expected: InputAction = command == "type"
            ? .element(.type(application: .foreground, query: query, text: "ada@example.com"))
            : .element(.fill(application: .foreground, query: query, text: "ada@example.com"))
        #expect(backend.action == expected)
    }

    @Test(
        "With --stdin a text argument beside the element is refused with the right form",
        arguments: ["type", "fill"], [["Email"], ["--id", "email"], ["--label", "Email"]]
    )
    func standardInputWithTextAndElement(command: String, element: [String]) async {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend(stdin: Data("ada@example.com".utf8))
        await expectInputFailure(
            arguments: [command, "ada@example.com"] + element + ["--stdin"],
            environment: backend.environment(capture: capture)
        )
        #expect(backend.calls.isEmpty)
        #expect(capture.stderr.contains("trail \(command) --stdin <element>"))
    }

    @Test("Type rejects mixed or oversized sources before discovering a device")
    func typeSourceValidation() async {
        let mixedCapture = InputCommandCapture()
        let mixedBackend = InputCommandBackend(stdin: Data("stdin".utf8))
        await expectInputFailure(
            arguments: ["type", "argument", "--stdin", "--focused"],
            environment: mixedBackend.environment(capture: mixedCapture)
        )
        #expect(mixedBackend.calls.isEmpty)

        let oversizedCapture = InputCommandCapture()
        let oversizedBackend = InputCommandBackend(
            stdin: Data(repeating: 65, count: InputLimits.maximumTextBytes + 1)
        )
        await expectInputFailure(
            arguments: ["type", "--stdin", "--focused"],
            environment: oversizedBackend.environment(capture: oversizedCapture)
        )
        #expect(oversizedBackend.calls.isEmpty)
    }

    @Test("Point and element selectors are mutually exclusive")
    func scopeValidation() async {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()
        await expectInputFailure(
            arguments: [
                "tap", "--at", "0.5,0.5", "--app", "app.example", "--id", "button",
            ],
            environment: backend.environment(capture: capture)
        )
        #expect(backend.calls.isEmpty)
    }

    @Test(
        "Device-wide controls dispatch the matching public physical action",
        arguments: DeviceWideInputVariant.allCases
    )
    fileprivate func deviceWideControls(_ variant: DeviceWideInputVariant) async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()

        try await TrailCommand.execute(
            arguments: [variant.commandName, "--device", "ios:explicit"],
            environment: backend.environment(capture: capture)
        )

        #expect(backend.calls == ["input:ios:explicit"])
        #expect(backend.action == variant.action)
        #expect(backend.completion == .dispatch)
        #expect(capture.stdout == "\(variant.kind.rawValue) performed\n")
        #expect(capture.stderr.isEmpty)
    }

    @Test("Every Input leaf transports one shared synchronization policy")
    func synchronizedInputPolicy() async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "swipe", "--from", "0.5,0.8", "--to", "0.5,0.2",
                "--app", "app.example", "--completion", "settled",
                "--timeout-ms", "1200", "--poll-ms", "40", "--quiet-ms", "180",
            ],
            environment: backend.environment(capture: capture)
        )

        let completion = try #require(backend.completion)
        #expect(completion.mode == .settled)
        #expect(completion.applicationID == "app.example")
        #expect(completion.timeoutMilliseconds == 1_200)
        #expect(completion.pollIntervalMilliseconds == 40)
        #expect(completion.quietWindowMilliseconds == 180)
    }

    @Test("Implicit waits leave the application for the runtime", arguments: [
        ["wait", "screen-change"], ["wait", "settled"], ["wait", "element", "appears", "Search"],
    ])
    func implicitWait(arguments: [String]) async throws {
        let backend = InputCommandBackend()
        try await TrailCommand.execute(arguments: arguments, environment: backend.environment(capture: InputCommandCapture()))
        if arguments[1] == "element" {
            let call = try #require(backend.elementWaitCall)
            #expect(call.applicationID == nil)
        } else {
            let call = try #require(backend.waitCall)
            #expect(call.applicationID == nil)
            #expect(call.policy.applicationID == nil)
        }
    }

    @Test("Explicit wait transports policy and prints the Runtime terminal")
    func explicitWait() async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "wait", "screen-change", "--app", "app.example", "--device", "ios:explicit",
                "--timeout-ms", "900", "--poll-ms", "30",
            ],
            environment: backend.environment(capture: capture)
        )

        let call = try #require(backend.waitCall)
        #expect(call.deviceID == "ios:explicit")
        #expect(call.applicationID == "app.example")
        #expect(call.policy.mode == .change)
        #expect(call.policy.timeoutMilliseconds == 900)
        #expect(call.policy.pollIntervalMilliseconds == 30)
        #expect(capture.stdout == "wait changed\napp.example\ne0 application\n")
        #expect(capture.stderr.isEmpty)
    }

    @Test("wait screen-change --json data is the SynchronizationBrief")
    func explicitWaitDetail() async throws {
        let jsonCapture = InputCommandCapture()
        try await TrailCommand.execute(
            arguments: ["wait", "screen-change", "--app", "app.example", "--device", "ios:explicit", "--json"],
            environment: InputCommandBackend().environment(capture: jsonCapture)
        )
        let data = try #require(try decodeInputJSON(jsonCapture.stdout)["data"] as? [String: Any])
        #expect(Set(data.keys) == ["terminal", "changed", "screen"])
        #expect(data["terminal"] as? String == "changed")
    }

    @Test("wait settled prints its verdict and the screen; --json data is the brief")
    func settledWait() async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()
        try await TrailCommand.execute(
            arguments: [
                "wait", "settled", "--app", "app.example", "--device", "ios:explicit", "--quiet-ms", "150",
            ],
            environment: backend.environment(capture: capture)
        )
        let call = try #require(backend.waitCall)
        #expect(call.policy.mode == .settled)
        #expect(call.policy.quietWindowMilliseconds == 150)
        // The fixture's wait ended `changed`; the verdict names the terminal the runtime gave.
        #expect(capture.stdout == "wait changed\napp.example\ne0 application\n")

        let jsonCapture = InputCommandCapture()
        try await TrailCommand.execute(
            arguments: [
                "wait", "settled", "--app", "app.example", "--device", "ios:explicit",
                "--json",
            ],
            environment: InputCommandBackend().environment(capture: jsonCapture)
        )
        let envelope = try decodeInputJSON(jsonCapture.stdout)
        #expect(envelope["command"] as? String == "wait.settled")
        let data = try #require(envelope["data"] as? [String: Any])
        #expect(Set(data.keys) == ["terminal", "changed", "screen"])
    }

    @Test("wait element transports trail tap's query and the condition (D7)")
    func elementWait() async throws {
        let capture = InputCommandCapture()
        let backend = InputCommandBackend()

        try await TrailCommand.execute(
            arguments: [
                "wait", "element", "has-text", "Total", "--role", "text", "--text", "R$ 10",
                "--app", "app.example", "--device", "ios:explicit",
                "--timeout-ms", "900", "--poll-ms", "30",
            ],
            environment: backend.environment(capture: capture)
        )

        let call = try #require(backend.elementWaitCall)
        #expect(call.deviceID == "ios:explicit")
        #expect(call.applicationID == "app.example")
        #expect(call.condition.until == .hasText)
        #expect(call.condition.text == "R$ 10")
        #expect(call.condition.query.value == "Total")
        #expect(call.condition.query.role == .text)
        #expect(call.timeoutMilliseconds == 900)
        #expect(call.pollIntervalMilliseconds == 30)
        #expect(capture.stdout == "element wait satisfied · present\n")
    }

    @Test("wait element refuses an unknown condition and text outside has-text")
    func elementWaitRefusals() async throws {
        let backend = InputCommandBackend()
        for arguments in [
            ["wait", "element", "visible", "Go", "--app", "app.example"],
            ["wait", "element", "appears", "Go", "--text", "x", "--app", "app.example"],
            ["wait", "element", "has-text", "Go", "--app", "app.example"],
        ] {
            await expectInputFailure(
                arguments: arguments + ["--device", "ios:explicit", "--json"],
                environment: backend.environment(capture: InputCommandCapture())
            )
        }
        #expect(backend.elementWaitCall == nil)
    }

    @Test("press-key repeats --modifier and mirrors the MCP modifiers parameter")
    func pressKeyModifiers() async throws {
        let backend = InputCommandBackend()
        try await TrailCommand.execute(
            arguments: [
                "press-key", "return", "--modifier", "shift", "--modifier", "command",
                "--device", "ios:explicit",
            ],
            environment: backend.environment(capture: InputCommandCapture())
        )
        #expect(backend.action == .physical(.pressKey(.return, modifiers: [.shift, .command])))

        let bare = InputCommandBackend()
        try await TrailCommand.execute(
            arguments: ["press-key", "return", "--device", "ios:explicit"],
            environment: bare.environment(capture: InputCommandCapture())
        )
        #expect(bare.action == .physical(.pressKey(.return)))

        let refused = InputCommandBackend()
        await expectInputFailure(
            arguments: ["press-key", "return", "--modifier", "meta", "--device", "ios:explicit", "--json"],
            environment: refused.environment(capture: InputCommandCapture())
        )
        #expect(refused.action == nil)
    }

    @Test(
        "Every R3 leaf remains parseable with its deliberate syntax",
        arguments: inputCommandArguments
    )
    func commandSurface(arguments: [String]) async throws {
        _ = try await TrailCommand.asyncParseAsRoot(arguments)
    }
}

private let inputCommandArguments: [[String]] = [
    ["tap", "--at", "0.5,0.5"],
    ["double-tap", "Continue", "--app", "app.example"],
    ["long-press", "--at", "0.5,0.5", "--duration-ms", "800"],
    ["swipe", "--from", "0.5,0.8", "--to", "0.5,0.2"],
    ["drag", "--from", "0.2,0.5", "--to", "0.8,0.5"],
    ["type", "hello", "--focused"],
    ["fill", "GRU", "Origem", "--app", "app.example"],
    ["fill", "--stdin", "--id", "city"],
    ["clear-text", "--id", "city"],
    ["press-key", "return"],
    ["press-key", "return", "--modifier", "shift", "--modifier", "control"],
    ["home"],
    ["back"],
    ["back", "--best-effort"],
    ["app-switcher"],
    ["shake"],
]

fileprivate enum DeviceWideInputVariant: String, CaseIterable, Sendable {
    case appSwitcher
    case shake

    var commandName: String {
        switch self {
        case .appSwitcher: "app-switcher"
        case .shake: "shake"
        }
    }

    var action: InputAction {
        switch self {
        case .appSwitcher: .physical(.appSwitcher)
        case .shake: .physical(.shake)
        }
    }

    var kind: InputActionKind {
        switch self {
        case .appSwitcher: .appSwitcher
        case .shake: .shake
        }
    }
}

private let inputCLIActionID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"

private struct InputWaitCall: Sendable {
    let deviceID: String
    let applicationID: String?
    let policy: InputCompletionPolicy
    let baseline: ObservationReference?
}

private final class InputCommandBackend: Sendable {
    private struct State: Sendable {
        var calls: [String] = []
        var action: InputAction?
        var completion: InputCompletionPolicy?
        var scrollIntoView: Bool?
        var waitCall: InputWaitCall?
        var elementWaitCall: InputElementWaitCall?
        var receiptSnapshot: PerceptionSnapshot?
    }

    private let state = Mutex(State())
    private let stdin: Data

    init(stdin: Data = Data()) {
        self.stdin = stdin
    }

    var calls: [String] { state.withLock { $0.calls } }
    var action: InputAction? { state.withLock { $0.action } }
    var completion: InputCompletionPolicy? { state.withLock { $0.completion } }
    var waitCall: InputWaitCall? { state.withLock { $0.waitCall } }
    var elementWaitCall: InputElementWaitCall? { state.withLock { $0.elementWaitCall } }
    var lastReceiptSnapshot: PerceptionSnapshot? { state.withLock { $0.receiptSnapshot } }

    func environment(capture: InputCommandCapture) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: [:],
            daemonStatus: { .stopped },
            ensureDaemon: { throw inputCLIUnexpected() },
            shutdownDaemon: { throw inputCLIUnexpected() },
            devices: {
                self.state.withLock { $0.calls.append("devices") }
                return inputCLIDevices
            },
            sessions: { throw inputCLIUnexpected() },
            probeSession: { _ in throw inputCLIUnexpected() },
            openSessionHold: { _ in throw inputCLIUnexpected() },
            performInput: { deviceID, action, completion, scrollIntoView, _ in
                self.state.withLock {
                    $0.calls.append("input:\(deviceID)")
                    $0.action = action
                    $0.completion = completion
                    $0.scrollIntoView = scrollIntoView
                }
                let canonicalDeviceID = deviceID == "@started" ? "ios:explicit" : deviceID
                let synchronization = completion.mode == .dispatch
                    ? nil
                    : inputCLIWaitResult(deviceID: canonicalDeviceID, applicationID: "app.example")
                        .synchronization
                self.state.withLock { $0.receiptSnapshot = synchronization?.terminalSnapshot }
                return inputCLIReceipt(
                    deviceID: canonicalDeviceID,
                    action: action,
                    synchronization: synchronization
                )
            },
            waitForSynchronization: { deviceID, applicationID, policy, baseline in
                self.state.withLock {
                    $0.calls.append("wait:\(deviceID)")
                    $0.waitCall = InputWaitCall(
                        deviceID: deviceID,
                        applicationID: applicationID,
                        policy: policy,
                        baseline: baseline
                    )
                }
                return inputCLIWaitResult(deviceID: deviceID, applicationID: applicationID ?? "app.example")
            },
            waitForElement: { deviceID, applicationID, condition, timeout, poll in
                self.state.withLock {
                    $0.calls.append("waitElement:\(deviceID)")
                    $0.elementWaitCall = InputElementWaitCall(
                        deviceID: deviceID,
                        applicationID: applicationID,
                        condition: condition,
                        timeoutMilliseconds: timeout,
                        pollIntervalMilliseconds: poll
                    )
                }
                return SynchronizationWaitResult(
                    synchronization: SynchronizationResult(
                        mode: .element,
                        terminal: .satisfied,
                        changed: false,
                        observationCount: 1,
                        timing: SynchronizationTiming(
                            firstChangeNanoseconds: nil,
                            settleNanoseconds: nil,
                            totalNanoseconds: 1
                        ),
                        element: ElementWaitOutcome(
                            until: condition.until,
                            satisfied: true,
                            state: .present,
                            matchedBy: .exact,
                            candidateCount: 1
                        )
                    ),
                    metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-element")
                )
            },
            readStandardInput: { self.stdin },
            waitForInterrupt: {},
            writeStandardOutput: { capture.appendStdout($0) },
            writeStandardError: { capture.appendStderr($0) }
        )
    }
}

private func inputCLIWaitResult(
    deviceID: String,
    applicationID: String
) -> SynchronizationWaitResult {
    let fingerprint = String(repeating: "b", count: 64)
    let metadata = ResponseMetadata(protocolVersion: .current, correlationID: "corr-wait")
    let snapshot = PerceptionSnapshot(
        snapshotID: "snapshot-wait",
        deviceID: deviceID,
        applicationID: applicationID,
        geometry: ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 390, height: 844),
            pixelSize: ScreenPixelSize(width: 1170, height: 2532),
            scale: 3,
            orientation: .portrait,
            devicePhysicalOrientation: .portrait
        ),
        quality: .complete,
        truncated: false,
        elements: [
            PerceptionElement(
                elementID: "node-0",
                stableID: "stable-" + String(repeating: "1", count: 64),
                index: 0,
                depth: 0,
                role: .application,
                platformRole: "Application",
                frameInScreenPoints: ScreenRect(x: 0, y: 0, width: 390, height: 844),
                enabled: true
            ),
        ],
        sessionID: "session-wait",
        generation: 4,
        mutationSequence: 1,
        capturedAtMonotonicNanoseconds: 10,
        semanticFingerprint: fingerprint,
        metadata: metadata
    )
    return SynchronizationWaitResult(
        synchronization: SynchronizationResult(
            mode: .change,
            terminal: .changed,
            changed: true,
            observationCount: 1,
            baseline: ObservationReference(
                snapshotID: "snapshot-baseline",
                deviceID: deviceID,
                applicationID: applicationID,
                sessionID: "session-wait",
                generation: 4,
                mutationSequence: 1,
                semanticFingerprint: String(repeating: "a", count: 64)
            ),
            terminalSnapshot: snapshot,
            timing: SynchronizationTiming(
                firstChangeNanoseconds: 5,
                settleNanoseconds: nil,
                totalNanoseconds: 5
            )
        ),
        metadata: metadata
    )
}

private final class InputCommandCapture: Sendable {
    private struct State: Sendable {
        var stdout = ""
        var stderr = ""
    }

    private let state = Mutex(State())
    var stdout: String { state.withLock { $0.stdout } }
    var stderr: String { state.withLock { $0.stderr } }
    func appendStdout(_ value: String) { state.withLock { $0.stdout += value } }
    func appendStderr(_ value: String) { state.withLock { $0.stderr += value } }
}

private let inputCLIDevices = DeviceList(
    devices: [
        DeviceDescriptor(
            deviceID: "ios:explicit",
            reference: "ios-exp",
            platform: .ios,
            environment: .simulator,
            name: "Input iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "boot-cli-input",
            sessionReadiness: .ready,
            diagnostic: nil,
            observedMonotonicNanoseconds: 1
        ),
    ],
    diagnostics: [],
    metadata: .init(protocolVersion: .current, correlationID: "corr-devices")
)

private func inputCLIReceipt(
    deviceID: String,
    action: InputAction,
    synchronization: SynchronizationResult? = nil
) -> ActionReceipt {
    let description = inputCLIActionDescription(action)
    return ActionReceipt(
        actionID: inputCLIActionID,
        deviceID: deviceID,
        sessionID: "session-cli-input",
        generation: 4,
        sequence: 7,
        kind: description.kind,
        scope: description.scope,
        outcome: .performed,
        action: .init(kind: description.kind, scope: description.scope),
        resolution: .init(method: description.scope == .physical ? .explicitPoint : .nativeElement),
        timing: .init(
            queueNanoseconds: 1,
            resolutionNanoseconds: 2,
            dispatchNanoseconds: 3,
            totalNanoseconds: 6
        ),
        synchronization: synchronization,
        fillVerification: {
            guard case let .element(.fill(_, _, text)) = action else { return nil }
            return FillVerification(outcome: .matched, observedValue: text)
        }(),
        metadata: .init(protocolVersion: .current, correlationID: "corr-input")
    )
}

private func inputCLIActionDescription(_ action: InputAction) -> (kind: InputActionKind, scope: InputScope) {
    switch action {
    case let .physical(action):
        let kind: InputActionKind = switch action {
        case .tap: .tap
        case .doubleTap: .doubleTap
        case .longPress: .longPress
        case .swipe: .swipe
        case .drag: .drag
        case .typeFocused: .type
        case .pressKey: .pressKey
        case .home: .home
        case .back: .back
        case .appSwitcher: .appSwitcher
        case .shake: .shake
        case .pressButton: .pressButton
        case let .multiTouch(gesture):
            switch gesture {
            case .tap: .tap
            case .swipe: .swipe
            case .pinch: .pinch
            case .paths: .multiTouch
            }
        }
        return (kind, .physical)
    case let .element(action):
        let kind: InputActionKind = switch action {
        case .tap: .tap
        case .doubleTap: .doubleTap
        case .longPress: .longPress
        case .type: .type
        case .fill: .fill
        case let .multiTouch(_, _, gesture):
            switch gesture {
            case .tap: .tap
            case .pinch: .pinch
            }
        }
        return (kind, .element)
    }
}

private func expectInputFailure(
    arguments: [String],
    environment: TrailCommandEnvironment
) async {
    do {
        try await TrailCommand.execute(arguments: arguments, environment: environment)
        Issue.record("Expected command failure: \(arguments.joined(separator: " "))")
    } catch {
        // The stable error envelope is emitted by runCommand before ExitCode.failure.
    }
}

private func decodeInputJSON(_ value: String) throws -> [String: Any] {
    let data = try #require(value.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func inputCLIUnexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected CLI test operation.")
}

private struct InputElementWaitCall: Sendable {
    let deviceID: String
    let applicationID: String?
    let condition: ElementWaitCondition
    let timeoutMilliseconds: UInt64
    let pollIntervalMilliseconds: UInt64
}
