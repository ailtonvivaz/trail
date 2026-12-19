import Foundation
import Testing
import TrailRuntime
import TrailWorkspace
@testable import TrailDaemon

@Suite("Scenario observations on the video clock")
struct DaemonVideoScenariosTests {
    @Test("Repeated publications preserve the first start and finish of each executed step")
    func repeatedObservations() throws {
        var video = DaemonVideoScenarios()
        var run = try Self.run()
        video.observe(run, at: 1)
        run.steps[0].verdict = .running
        video.observe(run, at: 10)
        video.observe(run, at: 15)
        run.steps[0].verdict = .passed
        run.steps[0].durationMilliseconds = 40
        video.observe(run, at: 20)
        video.observe(run, at: 25)
        run.steps[1].verdict = .running
        video.observe(run, at: 30)
        run.steps[1].verdict = .failed
        run.steps[1].code = "assertion_failed"
        run.steps[2].verdict = .skipped
        run.verdict = .failed
        video.observe(run, at: 40)
        video.observe(run, at: 45)

        #expect(video.steps(through: 50) == [
            VideoScenarioStep(
                runID: Self.id, index: 0, tool: "tap", outcome: .passed, partial: false,
                effectUncertain: false, startNanoseconds: 10, endNanoseconds: 20
            ),
            VideoScenarioStep(
                runID: Self.id, index: 1, tool: "assert_element", outcome: .failed, partial: false,
                effectUncertain: false, startNanoseconds: 30, endNanoseconds: 40
            ),
        ])
    }

    @Test("An input can have an uncertain effect on failure or cancellation", arguments: [false, true])
    func uncertainInput(cancelled: Bool) throws {
        var video = DaemonVideoScenarios()
        var run = try Self.run()
        run.steps[0].verdict = .running
        video.observe(run, at: 10)
        run.steps[0].verdict = .failed
        run.steps[0].code = cancelled ? "cancelled" : "action_outcome_unknown"
        run.steps[0].effectUncertain = true
        run.steps[1].verdict = .skipped
        run.steps[2].verdict = .skipped
        run.verdict = cancelled ? .cancelled : .failed
        video.observe(run, at: 20)

        #expect(video.steps(through: 50) == [
            VideoScenarioStep(
                runID: Self.id, index: 0, tool: "tap", outcome: cancelled ? .cancelled : .failed,
                partial: false, effectUncertain: true, startNanoseconds: 10, endNanoseconds: 20
            ),
        ])
    }

    @Test("A refusal before the first step is one run-level failure at the observed instant")
    func refused() throws {
        var video = DaemonVideoScenarios()
        var run = try Self.run()
        video.observe(run, at: 10)
        run.verdict = .failed
        run.error = try JSONDecoder().decode(
            ScenarioRun.Failure.self,
            from: Data(#"{"code":"invalid_argument","message":"Platform mismatch."}"#.utf8)
        )
        for index in run.steps.indices { run.steps[index].verdict = .skipped }
        video.observe(run, at: 20)
        video.observe(run, at: 25)

        #expect(video.steps(through: 50) == [
            VideoScenarioStep(
                runID: Self.id, index: nil, tool: nil, outcome: .failed, partial: false,
                effectUncertain: false, startNanoseconds: 20, endNanoseconds: 20
            ),
        ])
    }

    @Test("Joining a run includes the active step from zero and omits steps already finished")
    func joining() throws {
        var video = DaemonVideoScenarios()
        var run = try Self.run()
        run.steps[0].verdict = .passed
        run.steps[1].verdict = .running
        video.observe(run, at: 5, joining: true)
        video.observe(run, at: 10)
        run.steps[1].verdict = .passed
        video.observe(run, at: 20)

        #expect(video.steps(through: 50) == [
            VideoScenarioStep(
                runID: Self.id, index: 1, tool: "assert_element", outcome: .passed, partial: true,
                effectUncertain: false, startNanoseconds: 0, endNanoseconds: 20
            ),
        ])
    }

    @Test("A cancellation after the final successful step preserves both events")
    func cancelledAfterPassing() throws {
        var video = DaemonVideoScenarios()
        var run = try Self.run()
        run.steps.removeLast(2)
        run.steps[0].verdict = .running
        video.observe(run, at: 10)
        run.steps[0].verdict = .passed
        video.observe(run, at: 20)
        run.verdict = .cancelled
        video.observe(run, at: 30)

        #expect(video.steps(through: 50) == [
            VideoScenarioStep(
                runID: Self.id, index: 0, tool: "tap", outcome: .passed, partial: false,
                effectUncertain: false, startNanoseconds: 10, endNanoseconds: 20
            ),
            VideoScenarioStep(
                runID: Self.id, index: nil, tool: nil, outcome: .cancelled, partial: false,
                effectUncertain: false, startNanoseconds: 30, endNanoseconds: 30
            ),
        ])
    }

    @Test("Cancellation before dispatch is an instant and does not claim the recording so far")
    func cancelledBeforeDispatch() throws {
        var video = DaemonVideoScenarios()
        var run = try Self.run()
        video.observe(run, at: 10)
        run.steps[0].verdict = .failed
        run.steps[0].code = "cancelled"
        run.steps[1].verdict = .skipped
        run.steps[2].verdict = .skipped
        run.verdict = .cancelled
        video.observe(run, at: 30)

        #expect(video.steps(through: 50) == [
            VideoScenarioStep(
                runID: Self.id, index: 0, tool: "tap", outcome: .cancelled, partial: false,
                effectUncertain: false, startNanoseconds: 30, endNanoseconds: 30
            ),
        ])
    }

    @Test("Joining after a run has finished adds no past events")
    func finishedBeforeRecording() throws {
        var video = DaemonVideoScenarios()
        var run = try Self.run()
        for index in run.steps.indices { run.steps[index].verdict = .passed }
        run.verdict = .passed
        video.observe(run, at: 5, joining: true)

        #expect(video.steps(through: 50) == [])
    }

    @Test("Stopping before a step finishes leaves it incomplete even if its result arrives later", arguments: [false, true])
    func recordingStopped(lateResult: Bool) throws {
        var video = DaemonVideoScenarios()
        var run = try Self.run()
        run.steps[0].verdict = .running
        video.observe(run, at: 10)
        if lateResult {
            run.steps[0].verdict = .passed
            video.observe(run, at: 51)
            run.steps[1].verdict = .running
            video.observe(run, at: 52)
        }

        #expect(video.steps(through: 50) == [
            VideoScenarioStep(
                runID: Self.id, index: 0, tool: "tap", outcome: .incomplete, partial: true,
                effectUncertain: false, startNanoseconds: 10, endNanoseconds: 50
            ),
        ])
    }

    private static let id = "00000000-0000-4000-8000-000000000001"

    private static func run() throws -> ScenarioRun {
        let json = """
        {
          "id": "\(id)", "verdict": "running", "startedAt": 0, "app": "com.example.app",
          "scenario": {"name":"Orders","fileName":"orders.trailscn","sha256":"example"},
          "device": {"id":"example","platform":"ios"},
          "steps": [
            {"index":0,"tool":"tap","summary":"Tap Orders","verdict":"pending"},
            {"index":1,"tool":"assert_element","summary":"Check list","verdict":"pending"},
            {"index":2,"tool":"back","summary":"Go back","verdict":"pending"}
          ]
        }
        """
        return try JSONDecoder().decode(ScenarioRun.self, from: Data(json.utf8))
    }
}
