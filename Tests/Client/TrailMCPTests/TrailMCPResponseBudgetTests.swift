import Foundation
import MCP
import Testing
import TrailClient
import TrailLogging

@testable import TrailMCP

/// Response budget the standard answer of each tool, driven
/// through the real handler and a fake client with the fixed receipts of `TrailMCPBudgetFixtures`,
/// measured as the agent receives it (compact JSON of `structuredContent` plus the text content).
/// A response that grows past its limit fails the test. Compare the measured values, in order of
/// magnitude against the `structuredBytes` of the last benchmark run.
@Suite("TrailMCP response budget")
struct TrailMCPResponseBudgetTests {
    /// Limits in bytes: the measured size + 10%, rounded up.
    enum Limit {
        static let actionWithWait = 855  // measured 777
        static let actionDispatch = 40  // measured 36
        static let compactSnapshot = 751  // measured 682
        static let synchronizationSettled = 820  // measured 745
        static let scroll = 866  // measured 787
        static let devicesOfTen = 1_278  // measured 1_161
        static let appLaunch = 137  // measured 124
        static let error = 289  // measured 262
    }

    private typealias Fixtures = TrailMCPBudgetFixtures

    @Test("action with a wait: completion change, terminal snapshot compact")
    func actionWithWait() async throws {
        let receipt = try Fixtures.tapWithWait(policy: try changePolicy())
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.performInput = { _, _, _, _ in receipt }
        let definition = try #require(
            legacyInputDefinitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: nil
            ).first
        )

        let result = try await definition.handler([
            "deviceId": .string(Fixtures.deviceID),
            "action": ["scope": "element", "kind": "tap", "query": ["label": "Wi-Fi"]],
            "completion": ["mode": "change", "signal": "semantic"],
        ])

        let bytes = try measure("action-with-wait", result)
        #expect(result.isError == false)
        #expect(bytes <= Limit.actionWithWait, "measured \(bytes)")
    }

    @Test("action without a wait: dispatch")
    func actionDispatch() async throws {
        let receipt = try Fixtures.tapDispatch()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.performInput = { _, _, _, _ in receipt }
        let definition = try #require(
            legacyInputDefinitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: nil
            ).first
        )

        let result = try await definition.handler([
            "deviceId": .string(Fixtures.deviceID),
            "action": ["scope": "element", "kind": "tap", "query": ["label": "Wi-Fi"]],
        ])

        let bytes = try measure("action-dispatch", result)
        #expect(result.isError == false)
        #expect(bytes <= Limit.actionDispatch, "measured \(bytes)")
    }

    @Test("compact snapshot of a 15-element screen")
    func compactSnapshot() async throws {
        let snapshot = Fixtures.screen()
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.capturePerceptionSnapshot = { _, _ in snapshot }
        let definitions = OutputPerceptionTools.definitions(
            client: FakeTrailMCPClient(handlers: handlers),
            environmentDeviceID: nil
        )
        let definition = try #require(definitions.first { $0.tool.name == "snapshot" })

        let result = try await definition.handler([
            "deviceId": .string(Fixtures.deviceID),
            "applicationId": .string(Fixtures.applicationID),
        ])

        let bytes = try measure("snapshot-compact", result)
        #expect(result.isError == false)
        #expect(bytes <= Limit.compactSnapshot, "measured \(bytes)")
    }

    @Test("synchronization wait, settled, with the screen")
    func synchronizationSettled() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.waitForSynchronization = { _, _, policy, _, _ in Fixtures.settledWait(policy: policy) }
        let definition = try #require(
            legacySynchronizationDefinitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: nil
            ).first
        )

        let result = try await definition.handler([
            "deviceId": .string(Fixtures.deviceID),
            "applicationId": .string(Fixtures.applicationID),
            "policy": [
                "mode": "settled",
                "signal": "semantic",
                "timeoutMilliseconds": 2_000,
                "pollIntervalMilliseconds": 50,
                "quietWindowMilliseconds": 200,
            ],
        ])

        let bytes = try measure("wait-settled", result)
        #expect(result.isError == false)
        #expect(bytes <= Limit.synchronizationSettled, "measured \(bytes)")
    }

    @Test("scroll one page")
    func scroll() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.scroll = { scroll in
            Fixtures.scrollResult(
                deviceID: scroll.deviceID,
                applicationID: scroll.request.applicationID ?? Fixtures.applicationID
            )
        }
        let definition = try #require(
            ScrollTool.definitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: nil
            ).first
        )

        let result = try await definition.handler([
            "deviceId": .string(Fixtures.deviceID),
            "applicationId": .string(Fixtures.applicationID),
        ])

        let bytes = try measure("scroll", result)
        #expect(result.isError == false)
        #expect(bytes <= Limit.scroll, "measured \(bytes)")
    }

    @Test("device list of 10")
    func devicesOfTen() async throws {
        let list = Fixtures.deviceList()
        #expect(list.devices.count == 10)
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.devices = { list }
        let definitions = DeviceSessionTools.definitions(
            client: FakeTrailMCPClient(handlers: handlers),
            environmentDeviceID: nil
        )
        let definition = try #require(definitions.first { $0.tool.name == "list_devices" })

        let result = try await definition.handler([:])

        let bytes = try measure("devices-10", result)
        #expect(result.isError == false)
        #expect(bytes <= Limit.devicesOfTen, "measured \(bytes)")
    }

    @Test("app launch")
    func appLaunch() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.applicationOperation = { _, _ in Fixtures.appLaunchReceipt() }
        let definition = try #require(
            AppTool.unsplitDefinitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: nil
            ).first
        )

        let result = try await definition.handler([
            "operation": "launch",
            "deviceId": .string(Fixtures.deviceID),
            "applicationId": .string(Fixtures.applicationID),
        ])

        let bytes = try measure("app-launch", result)
        #expect(result.isError == false)
        #expect(bytes <= Limit.appLaunch, "measured \(bytes)")
    }

    @Test("error: a tap on an element that is not on screen")
    func error() async throws {
        var handlers = FakeTrailMCPClient.Handlers()
        handlers.performInput = { _, _, _, _ in
            throw TrailClientError(
                code: .targetNotFound,
                message: "raw daemon words",
                correlationID: "budget-error",
                details: [.init(key: "applicationId", value: Fixtures.applicationID)]
            )
        }
        let definition = try #require(
            legacyInputDefinitions(
                client: FakeTrailMCPClient(handlers: handlers),
                environmentDeviceID: nil
            ).first
        )

        let result: CallTool.Result
        do {
            _ = try await definition.handler([
                "deviceId": .string(Fixtures.deviceID),
                "action": ["scope": "element", "kind": "tap", "query": ["label": "Missing"]],
            ])
            Issue.record("The tap on a missing element should have thrown.")
            return
        } catch {
            // The server maps a thrown handler error to the error result the agent receives.
            result = TrailMCPResult.failure(
                error,
                toolName: "tap",
                logger: TrailLogger(.mcp, "tests.response-budget")
            )
        }

        let bytes = try measure("error", result)
        #expect(result.isError == true)
        #expect(bytes <= Limit.error, "measured \(bytes)")
    }

    // MARK: Measuring

    private func changePolicy() throws -> InputCompletionPolicy {
        try InputCompletionPolicy(
            mode: .change,
            signal: .semantic,
            applicationID: nil,
            timeoutMilliseconds: SynchronizationLimits.defaultTimeoutMilliseconds,
            pollIntervalMilliseconds: SynchronizationLimits.defaultPollIntervalMilliseconds,
            quietWindowMilliseconds: SynchronizationLimits.defaultQuietWindowMilliseconds,
            visualDifferenceThresholdPermille: SynchronizationLimits.defaultVisualDifferenceThresholdPermille
        )
    }

    /// What the agent receives: the compact JSON of `structuredContent` plus every text content.
    /// Prints one line per response so the values can be compared with `mcp-flow.tsv`.
    private func measure(_ name: String, _ result: CallTool.Result) throws -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let structured = try result.structuredContent.map { try encoder.encode($0).count } ?? 0
        var text = 0
        for content in result.content {
            if case let .text(value, _, _) = content { text += value.utf8.count }
        }
        let total = structured + text
        print("BUDGET \(name) structured=\(structured) text=\(text) total=\(total)")
        return total
    }
}
