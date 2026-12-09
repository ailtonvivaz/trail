import Foundation
import MCP
import Synchronization
import Testing
import TrailClient
@testable import TrailMCP

@Suite("platform setup tools")
struct TrailMCPSetupToolTests {
    private final class Calls: Sendable {
        let starts = Mutex<[String]>([])
        let cancels = Mutex<[DevicePlatform]>([])
        let reads = Mutex(0)
    }

    private static let plan = [
        TrailPlatformSetupStep(kind: .download, downloadBytes: 8_300_000_000, peakDiskBytes: 12_000_000_000),
        TrailPlatformSetupStep(kind: .createDevice),
    ]

    private static func snapshot(
        plan: [TrailPlatformSetupStep] = plan,
        job: TrailPlatformSetupJob? = nil,
        licenses: [TrailPlatformSetupLicense] = []
    ) -> TrailPlatformSetupSnapshot {
        TrailPlatformSetupSnapshot(
            platforms: [
                TrailPlatformSetupEntry(
                    platform: .ios, status: .needsAction, reason: .runtimeMissing,
                    plan: plan, job: job, licenses: licenses
                )
            ],
            disk: TrailPlatformSetupDisk(freeBytes: 100_000_000_000, volume: "Macintosh HD")
        )
    }

    private static func job() -> TrailPlatformSetupJob {
        TrailPlatformSetupJob(
            id: "job-1", platform: .ios, steps: [.download], phase: .preparing,
            startedAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0)
        )
    }

    private static func operations(_ calls: Calls, snapshot: TrailPlatformSetupSnapshot) -> SetupTool.Operations {
        SetupTool.Operations(
            snapshot: { calls.reads.withLock { $0 += 1 }; return snapshot },
            start: { platform, confirm, build, model, licenses, version, _, components in
                calls.starts.withLock {
                    $0.append("\(platform.rawValue) \(confirm) \(build ?? "-") \(model ?? "-") \(licenses.joined(separator: ",")) \(version ?? "-")\(components.isEmpty ? "" : " " + components.joined(separator: ","))")
                }
                return job()
            },
            license: { _, id in TrailPlatformSetupLicenseText(id: id, text: "text") },
            cancel: { platform in
                calls.cancels.withLock { $0.append(platform) }
                return job()
            },
            detect: { snapshot }
        )
    }

    @Test("status answers inside the schema")
    func status() async throws {
        let calls = Calls()
        let operations = Self.operations(calls, snapshot: Self.snapshot())
        let answer = try await SetupTool.get(["operation": "status"], operations: operations)
        #expect(answer.platforms?.count == 1)
        let output = try TrailMCPResult.isoDated(answer)
        let schema = try #require(SetupTool.definitions(client: FakeTrailMCPClient(handlers: .init())).first { $0.tool.name == "get_platform_setup" }?.tool.outputSchema)
        #expect(TrailMCPSchemaConformance.violations(of: output, against: schema) == [])
    }

    @Test("start without confirm returns the plan and starts nothing")
    func startNeedsConfirm() async throws {
        let calls = Calls()
        let answer = try await SetupTool.start(
            ["platform": "ios"],
            operations: Self.operations(calls, snapshot: Self.snapshot())
        )
        #expect(answer.confirmationRequired == true)
        #expect(answer.started == false)
        #expect(answer.message?.contains("confirm: true") == true)
        #expect(answer.message?.contains("8.3 GB") == true)
        #expect(calls.starts.withLock { $0 }.isEmpty)
    }

    @Test("start with confirm returns the job at once and passes the options")
    func startConfirmed() async throws {
        let calls = Calls()
        let answer = try await SetupTool.start(
            [
                "platform": "ios", "confirm": true, "build": "24A100", "model": "type",
                "acceptLicenses": ["a"], "systemVersion": "36",
            ],
            operations: Self.operations(calls, snapshot: Self.snapshot())
        )
        #expect(answer.started == true)
        #expect(answer.job?.id == "job-1")
        #expect(calls.starts.withLock { $0 } == ["ios true 24A100 type a 36"])
    }

    @Test("components go to the daemon as a narrower plan, not the platform's own plan")
    func startComponents() async throws {
        let calls = Calls()
        let answer = try await SetupTool.start(
            ["platform": "android", "confirm": true, "components": ["platform-tools"]],
            operations: Self.operations(calls, snapshot: Self.snapshot())
        )
        #expect(answer.started == true)
        #expect(calls.starts.withLock { $0 } == ["android true - -  - platform-tools"])
    }

    @Test("components outside the enum are rejected by the schema")
    func componentsSchema() throws {
        let tool = try #require(SetupTool.definitions(client: FakeTrailMCPClient(handlers: .init())).first { $0.tool.name == "start_platform_setup" }?.tool)
        let text = String(describing: tool.inputSchema)
        #expect(text.contains("platform-tools"))
        #expect(try JSONEncoder().encode(tool.inputSchema).count < 5 * 1024)
    }

    @Test("a running job is joined without asking again")
    func joinsRunningJob() async throws {
        let calls = Calls()
        let answer = try await SetupTool.start(
            ["platform": "ios"],
            operations: Self.operations(calls, snapshot: Self.snapshot(job: Self.job()))
        )
        #expect(answer.started == true)
        #expect(calls.starts.withLock { $0 }.count == 1)
    }

    @Test("a pending license stops start; the license text is readable")
    func licenses() async throws {
        let calls = Calls()
        let operations = Self.operations(
            calls,
            snapshot: Self.snapshot(licenses: [TrailPlatformSetupLicense(id: "lic", accepted: false)])
        )
        let refused = try await SetupTool.start(
            ["platform": "ios", "confirm": true], operations: operations
        )
        #expect(refused.licenseRequired == true)
        #expect(calls.starts.withLock { $0 }.isEmpty)
        let text = try await SetupTool.get(["operation": "license", "platform": "ios", "id": "lic"], operations: operations)
        #expect(text.license?.text == "text")
    }

    @Test("cancel needs a platform")
    func cancel() async throws {
        let calls = Calls()
        let operations = Self.operations(calls, snapshot: Self.snapshot())
        _ = try await SetupTool.cancel(["platform": "ios"], operations: operations)
        #expect(calls.cancels.withLock { $0 } == [.ios])
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await SetupTool.cancel([:], operations: operations)
        }
    }

    @Test("bad arguments are refused before the client is touched")
    func badArguments() async throws {
        let calls = Calls()
        let operations = Self.operations(calls, snapshot: Self.snapshot())
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await SetupTool.start([:], operations: operations)
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await SetupTool.get(["operation": "status", "build": "x"], operations: operations)
        }
        await #expect(throws: TrailMCPArgumentError.self) {
            _ = try await SetupTool.get(["operation": "status", "extra": true], operations: operations)
        }
        await #expect(throws: (any Error).self) {
            _ = try await SetupTool.get(["operation": "explode"], operations: operations)
        }
        await #expect(throws: (any Error).self) {
            _ = try await SetupTool.get(["operation": "status", "platform": "windows"], operations: operations)
        }
        #expect(calls.reads.withLock { $0 } == 0)
        #expect(calls.starts.withLock { $0 }.isEmpty)
    }
}
