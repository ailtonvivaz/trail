import ArgumentParser
import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail CLI scroll")
struct TrailScrollCommandTests {
    @Test("a query scrolls until the element is actionable, in auto direction, with the defaults")
    func queryDefaults() async throws {
        let backend = ScrollCommandBackend()

        try await TrailCommand.execute(
            arguments: ["scroll", "Pagar", "--role", "button", "--app", "app.example", "--device", "ios:explicit"],
            environment: backend.environment()
        )

        let call = try #require(backend.call)
        #expect(call.deviceID == "ios:explicit")
        #expect(call.request.applicationID == "app.example")
        #expect(call.request.until?.until == .actionable)
        #expect(call.request.until?.query.value == "Pagar")
        #expect(call.request.until?.query.role == .button)
        #expect(call.request.direction == .auto)
        #expect(call.request.within == nil)
        #expect(call.request.maxSwipes == ScrollLimits.defaultMaxSwipes)
        #expect(call.request.timeoutMilliseconds == ScrollLimits.defaultTimeoutMilliseconds)
        #expect(backend.stdout == "scrolled 3 swipes down · element actionable\n")
    }

    @Test("a direction word can still select a real element")
    func directionNamedElement() async throws {
        let backend = ScrollCommandBackend()
        try await TrailCommand.execute(
            arguments: ["scroll", "down", "--device", "ios:explicit"],
            environment: backend.environment()
        )
        #expect(backend.call?.request.until?.query.value == "down")
        #expect(backend.stdout == "scrolled 3 swipes down · element actionable\n")
    }

    @Test("only a missing bare direction word suggests --direction", arguments: [
        (["up"], true), (["down"], true), (["left"], true), (["right"], true),
        (["auto"], false), (["Pagar"], false),
        (["down", "--role", "button"], false), (["left", "--direction", "up"], false),
        (["right", "--until", "appears"], false),
    ])
    func positionalDirection(_ arguments: [String], suggestsDirection: Bool) async throws {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/88
        let backend = ScrollCommandBackend()
        let failure = TrailClientError(
            code: .targetNotFound,
            message: "The list ended without the element coming into view.",
            correlationID: "corr-cli-scroll",
            details: [.init(key: "reason", value: "end_of_list")]
        )
        await #expect(throws: ExitCode.failure) {
            try await TrailCommand.execute(
                arguments: ["scroll"] + arguments + ["--device", "ios:explicit", "--json"],
                environment: backend.environment(scrollError: failure)
            )
        }
        let data = Data(backend.stdout.utf8)
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let error = try #require(envelope["error"] as? [String: Any])
        let hint = "The positional argument names an element. "
            + "To scroll one page, use `trail scroll --direction \(arguments[0])`."
        var details = [["key": "reason", "value": "end_of_list"]]
        if suggestsDirection { details.append(["key": "remediation", "value": hint]) }
        #expect(error["code"] as? String == "target_not_found")
        #expect(error["message"] as? String == failure.message)
        #expect(error["correlationId"] as? String == failure.correlationID)
        #expect(error["details"] as? [[String: String]] == details)
        let lines = backend.stderr.components(separatedBy: "\n")
        #expect(lines.first == "error [target_not_found]: \(failure.message)")
        #expect(lines.filter { $0.hasPrefix("remediation:") } == (suggestsDirection ? ["remediation: \(hint)"] : []))
        #expect(lines.contains { $0.hasPrefix("next:") } == !suggestsDirection)
    }

    @Test("--detail is not an accepted option")
    func detailIsRejected() async {
        let backend = ScrollCommandBackend()
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: [
                    "scroll", "Pagar", "--app", "app.example", "--device", "ios:explicit", "--detail", "full",
                ],
                environment: backend.environment()
            )
        }
        #expect(backend.call == nil)
    }

    @Test("no query scrolls one page; every option reaches the request")
    func optionsReachRequest() async throws {
        let pageBackend = ScrollCommandBackend()
        try await TrailCommand.execute(
            arguments: ["scroll", "--device", "ios:explicit"],
            environment: pageBackend.environment()
        )
        #expect(pageBackend.call?.request.until == nil)

        let backend = ScrollCommandBackend()
        try await TrailCommand.execute(
            arguments: [
                "scroll", "--label", "Total", "--until", "has-text", "--text", "R$ 10",
                "--direction", "up", "--within-id", "feed", "--within-role", "list",
                "--max-swipes", "4", "--timeout-ms", "9000", "--device", "ios:explicit",
            ],
            environment: backend.environment()
        )
        let request = try #require(backend.call?.request)
        #expect(request.until?.until == .hasText)
        #expect(request.until?.text == "R$ 10")
        #expect(request.until?.query.label == "Total")
        #expect(request.direction == .up)
        #expect(request.within?.accessibilityIdentifier == "feed")
        #expect(request.within?.role == .list)
        #expect(request.maxSwipes == 4)
        #expect(request.timeoutMilliseconds == 9_000)
    }

    @Test("--json emits one envelope with the outcome")
    func jsonEnvelope() async throws {
        let backend = ScrollCommandBackend()

        try await TrailCommand.execute(
            arguments: ["scroll", "--device", "ios:explicit", "--json"],
            environment: backend.environment()
        )

        let data = try #require(backend.stdout.data(using: .utf8))
        let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(envelope["command"] as? String == "scroll")
        let payload = try #require(envelope["data"] as? [String: Any])
        // The ScrollBrief: flat movement, no container id, no metadata.
        #expect(payload["swipes"] as? Int == 3)
        #expect(payload["direction"] as? String == "down")
        #expect(payload["reachedEnd"] as? Bool == false)
        #expect(Set(payload.keys) == ["swipes", "direction", "reachedEnd"])
        #expect(backend.stdout.split(separator: "\n").count == 1)
    }

    @Test("bad combinations are refused before any device is touched")
    func refusals() async {
        let cases: [[String]] = [
            ["scroll", "--until", "appears"],
            ["scroll", "Pagar", "--until", "disappears"],
            ["scroll", "Pagar", "--direction", "sideways"],
            ["scroll", "Pagar", "--max-swipes", "0"],
            ["scroll", "Pagar", "--within-role", "nope"],
            ["scroll", "Pagar", "--text", "x", "--until", "actionable"],
        ]
        for arguments in cases {
            let backend = ScrollCommandBackend()
            var failed = false
            do {
                try await TrailCommand.execute(
                    arguments: arguments + ["--device", "ios:explicit"],
                    environment: backend.environment()
                )
            } catch {
                failed = true
            }
            #expect(failed, "\(arguments) should fail")
            #expect(backend.call == nil, "\(arguments) reached the daemon")
        }
    }

    @Test("input takes --scroll-into-view for an element action and refuses it for a point")
    func inputScrollIntoView() async throws {
        let backend = ScrollCommandBackend()
        try await TrailCommand.execute(
            arguments: [
                "tap", "Pagar", "--app", "app.example", "--scroll-into-view", "--device", "ios:explicit",
            ],
            environment: backend.environment()
        )
        #expect(backend.inputScrollIntoView == true)

        let point = ScrollCommandBackend()
        var failed = false
        do {
            try await TrailCommand.execute(
                arguments: ["tap", "--at", "0.5,0.5", "--scroll-into-view", "--device", "ios:explicit"],
                environment: point.environment()
            )
        } catch {
            failed = true
        }
        #expect(failed)
        #expect(point.inputScrollIntoView == nil)
    }
}

private struct ScrollCall: Sendable {
    let deviceID: String
    let request: ScrollRequest
}

private final class ScrollCommandBackend: Sendable {
    private struct State: Sendable {
        var call: ScrollCall?
        var inputScrollIntoView: Bool?
        var stdout = ""
        var stderr = ""
    }

    private let state = Mutex(State())

    var call: ScrollCall? { state.withLock { $0.call } }
    var inputScrollIntoView: Bool? { state.withLock { $0.inputScrollIntoView } }
    var stdout: String { state.withLock { $0.stdout } }
    var stderr: String { state.withLock { $0.stderr } }

    func environment(scrollError: TrailClientError? = nil) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            variables: [:],
            daemonStatus: { .stopped },
            ensureDaemon: { throw scrollCLIUnexpected() },
            shutdownDaemon: { throw scrollCLIUnexpected() },
            devices: { throw scrollCLIUnexpected() },
            sessions: { throw scrollCLIUnexpected() },
            probeSession: { _ in throw scrollCLIUnexpected() },
            openSessionHold: { _ in throw scrollCLIUnexpected() },
            performInput: { deviceID, action, _, scrollIntoView, _ in
                self.state.withLock { $0.inputScrollIntoView = scrollIntoView }
                return ActionReceipt(
                    actionID: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                    deviceID: deviceID,
                    sessionID: "session-cli-scroll",
                    generation: 1,
                    sequence: 1,
                    kind: .tap,
                    scope: .element,
                    outcome: .performed,
                    action: .init(kind: .tap, scope: .element),
                    resolution: nil,
                    timing: .init(
                        queueNanoseconds: 1,
                        resolutionNanoseconds: 1,
                        dispatchNanoseconds: 1,
                        totalNanoseconds: 3
                    ),
                    scroll: ScrollOutcome(swipes: 2, direction: .down, reachedEnd: false),
                    metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-cli-scroll")
                )
            },
            scroll: { deviceID, request in
                self.state.withLock { $0.call = ScrollCall(deviceID: deviceID, request: request) }
                if let scrollError { throw scrollError }
                return ScrollResult(
                    deviceID: deviceID,
                    applicationID: request.applicationID ?? "app.selected",
                    scroll: ScrollOutcome(swipes: 3, direction: .down, containerID: "node-2", reachedEnd: false),
                    element: request.until.map {
                        ElementWaitOutcome(
                            until: $0.until,
                            satisfied: true,
                            state: .actionable,
                            matchedBy: .exact,
                            candidateCount: 1
                        )
                    },
                    metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-cli-scroll")
                )
            },
            readStandardInput: { Data() },
            waitForInterrupt: {},
            writeStandardOutput: { value in self.state.withLock { $0.stdout += value } },
            writeStandardError: { value in self.state.withLock { $0.stderr += value } }
        )
    }
}

private func scrollCLIUnexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected CLI test operation.")
}
