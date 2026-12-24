#if DEBUG
import Foundation
import TrailClient
import TrailLogging

/// A Scenario's Run for the sample data, decoded as a Mac sends it.
enum SampleScenarioRun {
    private static let logger = TrailLogger(.app, "sample-scenario")

    /// Running at the sixth step of twelve; `fails` adds the state after that step failed.
    static func states(startedByAgent: Bool, fails: Bool) -> [TrailScenarioRunResult] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let verdicts = fails ? ["running", "failed"] : ["running"]
        do {
            return try verdicts.map { verdict in
                let data = try JSONSerialization.data(withJSONObject: run(verdict: verdict, startedByAgent: startedByAgent))
                return try decoder.decode(TrailScenarioRunResult.self, from: data)
            }
        } catch {
            logger.error("Sample Scenario not decoded \(error: error)")
            return []
        }
    }

    private static func run(verdict: String, startedByAgent: Bool) -> [String: Any] {
        let current = 5
        let calls: [(tool: String, arguments: [String: Any])] = [
            ("launch_app", ["relaunch": true]),
            ("wait_for_element", ["query": ["label": "Sign In"]]),
            ("tap", ["query": ["label": "Sign In"]]),
            ("fill", ["query": ["label": "Email"], "text": "ana@example.com"]),
            ("fill", ["query": ["label": "Password"], "text": "${PASSWORD}"]),
            ("tap", ["query": ["label": "Continue"]]),
            ("wait_for_element", ["query": ["label": "Home"]]),
            ("scroll", ["direction": "down"]),
            ("tap", ["query": ["label": "Profile"]]),
            ("wait_for_element", ["query": ["label": "Ana"]]),
            ("tap", ["query": ["label": "Sign Out"]]),
            ("wait_for_element", ["query": ["label": "Sign In"]]),
        ]
        let steps = calls.enumerated().map { index, call -> [String: Any] in
            let state = index < current ? "passed" : index > current ? (verdict == "running" ? "pending" : "skipped") : verdict
            return ["index": index, "tool": call.tool, "summary": call.tool, "arguments": call.arguments, "verdict": state]
        }
        return ["run": [
            "id": "sample-run",
            "scenario": ["name": "Sign In", "fileName": "sign-in.trail", "sha256": ""],
            "device": ["id": "sample", "platform": "ios"],
            "app": "com.example.app",
            "startedBy": startedByAgent
                ? ["clientKind": "mcp", "clientName": "claude-code"]
                : ["clientKind": "desktop"],
            "startedAt": "2026-01-01T12:00:00Z",
            "verdict": verdict,
            "steps": steps,
        ] as [String: Any]]
    }
}
#endif
