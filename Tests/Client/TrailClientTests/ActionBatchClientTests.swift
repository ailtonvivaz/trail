import Foundation
import Testing
import TrailAPITypes
import TrailToolCalls
@testable import TrailClient

@Suite("Action batch client")
struct ActionBatchClientTests {
    private static let started = Date(timeIntervalSince1970: 1_800_000_000)

    private static func wireResult() -> Components.Schemas.ActionBatchResult {
        .init(
            batchId: "4f6c1a8e-2b1d-4c55-9a77-1f0e2d3c4b5a",
            deviceId: "ios-simulator:DEVICE",
            verdict: .failed,
            startedAt: started,
            finishedAt: started.addingTimeInterval(2),
            stoppedAt: 1,
            steps: [
                .init(index: 0, tool: "fill", summary: "fill @e3", verdict: .passed, durationMilliseconds: 420),
                .init(
                    index: 1, id: "submit", tool: "tap", summary: "tap \"Save\"", verdict: .failed,
                    code: "target_not_found", message: "No element matched.", durationMilliseconds: 10_000,
                    effectUncertain: false
                ),
                .init(index: 2, tool: "wait_for_settled", summary: "wait_for_settled", verdict: .skipped),
            ]
        )
    }

    @Test("A wire result maps to the client's result, step by step")
    func mapsResult() throws {
        let result = try ActionBatchWireMapper.result(Self.wireResult())

        #expect(result == TrailActionBatchResult(
            batchID: "4f6c1a8e-2b1d-4c55-9a77-1f0e2d3c4b5a",
            deviceID: "ios-simulator:DEVICE",
            verdict: .failed,
            startedAt: Self.started,
            finishedAt: Self.started.addingTimeInterval(2),
            stoppedAt: 1,
            steps: [
                .init(index: 0, tool: "fill", summary: "fill @e3", verdict: .passed, durationMilliseconds: 420),
                .init(
                    index: 1, id: "submit", tool: "tap", summary: "tap \"Save\"", verdict: .failed,
                    code: "target_not_found", message: "No element matched.", durationMilliseconds: 10_000,
                    effectUncertain: false
                ),
                .init(index: 2, tool: "wait_for_settled", summary: "wait_for_settled", verdict: .skipped),
            ]
        ))
    }

    @Test("The brief lists the steps that ran, counts the skipped ones and counts the stop from 1")
    func brief() throws {
        let brief = ActionBatchBrief(try ActionBatchWireMapper.result(Self.wireResult()))
        let json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(brief)) as? [String: Any]
        )

        #expect(json["batchId"] as? String == "4f6c1a8e-2b1d-4c55-9a77-1f0e2d3c4b5a")
        #expect(json["verdict"] as? String == "failed")
        #expect(json["stoppedAt"] as? Int == 2)
        #expect(json["skipped"] as? Int == 1)
        #expect(json["screen"] == nil)
        let steps = try #require(json["steps"] as? [[String: Any]])
        #expect(steps.count == 2)
        #expect(Set(steps[0].keys) == ["summary", "verdict"])
        #expect(Set(steps[1].keys) == ["summary", "verdict", "id", "code", "message"])
    }

    @Test("A step's detail keeps the keys of its own call")
    func detail() throws {
        let detail = try ActionBatchWireMapper.detail(.init(
            result: Self.wireResult(),
            steps: [.init(index: 0, applicationOperation: .launch, applicationId: "com.example.app")]
        ))

        #expect(detail.steps == [.object([
            "index": .integer(0),
            "applicationOperation": .string("launch"),
            "applicationId": .string("com.example.app"),
        ])])
    }

    @Test("A step goes on the wire as the same JSON object")
    func wireStep() throws {
        let step: TrailActionBatchStep = [
            "fill": .object(["query": .string("@e3"), "text": .string("${EMAIL}")]),
            "id": .string("email"),
        ]
        let wire = try ActionBatchWireMapper.wireStep(step)
        let back = try JSONDecoder().decode(TrailActionBatchStep.self, from: JSONEncoder().encode(wire))

        #expect(back == step)
    }
}

@Suite("Action batch variables")
struct ActionBatchVariablesTests {
    private let steps: [TrailActionBatchStep] = [
        ["fill": .object(["query": .string("login.email"), "text": .string("${EMAIL}")])],
        ["fill": .object(["query": .string("login.password"), "text": .string("${PASSWORD}")])],
    ]

    @Test("Explicit values win over TRAIL_VAR_ ones, and nothing else is read")
    func resolves() throws {
        let values = try TrailActionBatchVariables.resolve(
            steps: steps,
            explicit: ["EMAIL": "ada@example.com"],
            environment: [
                "TRAIL_VAR_EMAIL": "grace@example.com",
                "TRAIL_VAR_PASSWORD": "hunter2",
                "GITHUB_TOKEN": "never-read",
            ]
        )

        #expect(values == ["EMAIL": "ada@example.com", "PASSWORD": "hunter2"])
    }

    @Test("A name set only without the prefix has no value")
    func unprefixedIsIgnored() {
        #expect(throws: TrailClientError(
            code: .invalidArgument,
            message: "No value for ${PASSWORD}. Set TRAIL_VAR_PASSWORD in the environment.",
            details: [.init(key: "variable", value: "PASSWORD")]
        )) {
            try TrailActionBatchVariables.resolve(
                steps: steps,
                explicit: ["EMAIL": "ada@example.com"],
                environment: ["PASSWORD": "hunter2"]
            )
        }
    }
}

extension ActionBatchVariablesTests {
    @Test("A variable outside text and query is refused, so its value cannot leave in launch arguments")
    func onlyTextAndQuery() {
        #expect(throws: TrailClientError(
            code: .invalidArgument,
            message: "Step 1 (launch_app): ${PASSWORD} goes only in text or query, never in arguments.",
            details: [.init(key: "step", value: "1"), .init(key: "field", value: "arguments")]
        )) {
            try TrailActionBatchVariables.resolve(
                steps: [["launch_app": .object([
                    "applicationId": .string("com.example.app"),
                    "arguments": .array([.string("${PASSWORD}")]),
                ])]],
                environment: ["TRAIL_VAR_PASSWORD": "hunter2"]
            )
        }
    }
}

extension ActionBatchVariablesTests {
    @Test("A batch that opens a URL cannot use a variable")
    func noNavigationWithVariables() {
        #expect(throws: TrailClientError(
            code: .invalidArgument,
            message: "Step 1 (open_url): a batch that opens a URL cannot use ${NAME}; open it in its own call first.",
            details: [.init(key: "step", value: "1"), .init(key: "tool", value: "open_url")]
        )) {
            try TrailActionBatchVariables.resolve(
                steps: [
                    ["open_url": .object(["url": .string("https://example.com/login")])],
                    ["type_text": .object(["text": .string("${PASSWORD}")])],
                ],
                environment: ["TRAIL_VAR_PASSWORD": "hunter2"]
            )
        }
    }
}

extension ActionBatchVariablesTests {
    @Test("A batch refusal reaches an agent with its step, tool and argument")
    func refusalGuidance() {
        let error = TrailClientError(
            code: .invalidArgument,
            message: "Step 2 (tap): Unknown argument speed.",
            details: [.init(key: "step", value: "2"), .init(key: "tool", value: "tap"), .init(key: "field", value: "speed")]
        )

        #expect(error.guidance(for: .mcp) == "Step 2 (tap): Unknown argument speed. Nothing ran.")
    }
}
