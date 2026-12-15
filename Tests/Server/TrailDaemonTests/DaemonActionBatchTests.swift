import Foundation
import OpenAPIRuntime
import Testing
import TrailAPITypes
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailDaemon

/// The batch routes over a real application and runtime on the fake adapter: one app with a
/// "Continue" button.
@Suite("Daemon action batches")
struct DaemonActionBatchTests {
    static let applicationID = "app.trail.batch"
    static let application = #"{"kind": "identifier", "identifier": "app.trail.batch"}"#

    @Test("A batch runs every step through the single calls and answers one line per step")
    func runsSteps() async throws {
        let fixture = try Self.makeFixture()
        let batchID = UUID().uuidString.lowercased()
        let output = try await fixture.handler.runActionBatch(Self.request(batchID: batchID, fixture: fixture, steps: [
            #"{"tap": {"query": {"label": "Continue"}, "application": \#(Self.application)}, "timeout": "300ms"}"#,
            // The fake has no screen image to settle a physical step on: it only dispatches.
            #"{"press_key": {"key": "return", "completion": {"mode": "dispatch"}}}"#,
        ]))
        let result = try Self.ok(output).body.json.result

        #expect(result.batchId == batchID)
        #expect(result.verdict == .passed)
        #expect(result.steps.map(\.verdict) == [.passed, .passed], "\(result.steps.map { $0.message ?? "" })")
        #expect(result.steps.map(\.summary) == ["tap label \"Continue\"", "press_key return"])
        #expect(result.synchronization != nil)
        let inputs = await fixture.adapter.recordedEvents().filter { $0.stage == .input }
        #expect(inputs.count == 2)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("An eN read on the screen a batch answers names that same element")
    func referencesMatchTheScreenShown() async throws {
        let fixture = try Self.makeFixture()
        var input = try Self.request(fixture: fixture, steps: [
            #"{"wait_for_settled": {"applicationId": "app.trail.batch", "timeoutMilliseconds": 300}}"#,
        ])
        if case var .json(body) = input.body {
            body.perceptionProjection = .agent
            input = .init(headers: input.headers, body: .json(body))
        }
        let result = try Self.ok(try await fixture.handler.runActionBatch(input)).body.json.result
        let shown = try #require(result.synchronization?.terminalSnapshot?.elements.first { $0.label == "Continue" })
        let number = try #require(shown.elementId.split(separator: "-").last)
        let reader = AgentScreenReferences.Reader(
            deviceID: fixture.device.deviceID,
            kind: try DaemonWireMapper.sessionClientKind(.test),
            instanceID: "daemon-batch-tests"
        )

        let resolved = try #require(AgentScreenReferences.shared.resolve("e\(number)", for: reader))
        #expect(resolved.stableID.hasPrefix(shown.stableId))
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A bad step refuses the whole batch before anything runs")
    func refusesBeforeRunning() async throws {
        let fixture = try Self.makeFixture()
        let output = try await fixture.handler.runActionBatch(Self.request(fixture: fixture, steps: [
            #"{"tap": {"query": {"label": "Continue"}, "application": \#(Self.application)}}"#,
            #"{"tap": {"query": {"label": "Continue"}, "speed": 3}}"#,
        ]))
        let error = try Self.failure(output)

        #expect(error.code == .invalidArgument)
        #expect(error.details.contains(.init(key: "step", value: "2")))
        #expect(error.details.contains(.init(key: "field", value: "speed")))
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A reference this client was never shown refuses the batch before anything runs")
    func staleReference() async throws {
        let fixture = try Self.makeFixture()
        let output = try await fixture.handler.runActionBatch(Self.request(fixture: fixture, steps: [
            #"{"tap": {"query": {"label": "Continue"}, "application": \#(Self.application)}}"#,
            #"{"tap": {"query": "@e7"}}"#,
        ]))
        let error = try Self.failure(output)

        #expect(error.code == .targetNotFound)
        #expect(error.details.contains(.init(key: "step", value: "2")))
        #expect(error.details.contains(.init(key: "reason", value: "stale_ref")))
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("On a simulator, erasing app data needs no confirmation: the batch starts and the earlier steps run")
    func erasingNeedsNoConfirmation() async throws {
        let fixture = try Self.makeFixture()
        let output = try await fixture.handler.runActionBatch(Self.request(fixture: fixture, steps: [
            #"{"tap": {"query": {"label": "Continue"}, "application": \#(Self.application)}}"#,
            #"{"erase_app": {"operation": "clear_data", "applicationId": "app.trail.batch"}}"#,
        ]))
        let result = try Self.ok(output).body.json.result

        #expect(result.steps[0].verdict == .passed)
        #expect(result.steps.allSatisfy { $0.code != "confirmation_required" })
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.count == 1)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A batch that opens a URL cannot fill ${NAME}, and ${NAME} stays out of other arguments")
    func variablesStayInTextAndQuery() async throws {
        let fixture = try Self.makeFixture()
        let navigation = try Self.failure(try await fixture.handler.runActionBatch(Self.request(
            fixture: fixture,
            steps: [
                #"{"open_url": {"url": "https://example.com/login"}}"#,
                #"{"type_text": {"text": "${PASSWORD}"}}"#,
            ],
            secrets: ["PASSWORD": "hunter2"]
        )))
        let launch = try Self.failure(try await fixture.handler.runActionBatch(Self.request(
            fixture: fixture,
            steps: [#"{"launch_app": {"applicationId": "app.trail.batch", "arguments": ["${PASSWORD}"]}}"#],
            secrets: ["PASSWORD": "hunter2"]
        )))

        #expect(navigation.code == .invalidArgument)
        #expect(navigation.details.contains(.init(key: "tool", value: "open_url")))
        #expect(launch.details.contains(.init(key: "field", value: "arguments")))
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .input }.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Trail never repeats a secret in its own text, in the result or the detail by id")
    func secretsMasked() async throws {
        let fixture = try Self.makeFixture()
        let batchID = UUID().uuidString.lowercased()
        let output = try await fixture.handler.runActionBatch(Self.request(
            batchID: batchID,
            fixture: fixture,
            steps: [
                #"{"type_text": {"text": "${PASSWORD}", "completion": {"mode": "dispatch"}}}"#,
                #"{"wait_for_element": {"query": "${PASSWORD}", "until": "appears", "timeoutMilliseconds": 200, "applicationId": "app.trail.batch"}}"#,
            ],
            secrets: ["PASSWORD": "hunter2"]
        ))
        let result = try Self.ok(output).body.json.result
        let detail = try Self.detail(try await fixture.handler.readActionBatch(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(batchId: batchID))
        )))

        #expect(result.steps.map(\.verdict) == [.passed, .failed], "\(result.steps.map { "\($0.code ?? "") \($0.message ?? "")" })")
        #expect(result.steps[1].code == "sync_timeout")
        #expect(!Self.json(result).contains("hunter2"))
        #expect(!Self.json(detail).contains("hunter2"))
        try #require(detail.steps.map(\.index) == [0, 1])
        #expect(detail.steps[0].receipt?.kind == ._type)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("An id that never ran is not found; a finished batch cancels to its result")
    func readAndCancel() async throws {
        let fixture = try Self.makeFixture()
        let unknown = try await fixture.handler.readActionBatch(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(batchId: UUID().uuidString.lowercased()))
        ))
        guard case let .default(_, response) = unknown else {
            Issue.record("An unknown batch was found")
            return
        }
        #expect(try response.body.json.error.code == .invalidArgument)

        let batchID = UUID().uuidString.lowercased()
        _ = try await fixture.handler.runActionBatch(Self.request(batchID: batchID, fixture: fixture, steps: [
            #"{"go_home": {"completion": {"mode": "dispatch"}}}"#,
        ]))
        let cancelled = try await fixture.handler.cancelActionBatch(.init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(batchId: batchID))
        ))
        guard case let .ok(response) = cancelled else {
            Issue.record("The finished batch was not returned")
            return
        }
        #expect(try response.body.json.result.verdict == .passed)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("An assertion answers passed when the element shows and not passed when it does not")
    func assertion() async throws {
        let fixture = try Self.makeFixture()
        func assert(_ label: String) async throws -> Bool {
            let output = try await fixture.handler.assertElement(.init(
                headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
                body: .json(.init(
                    deviceId: fixture.device.deviceID.rawValue,
                    clientKind: .test,
                    clientInstanceId: "daemon-batch-tests",
                    applicationId: Self.applicationID,
                    element: .init(query: .init(label: label), until: .appears),
                    timeoutMilliseconds: 200
                ))
            ))
            guard case let .ok(response) = output else {
                Issue.record("The assertion failed as an error")
                return false
            }
            return try response.body.json.passed
        }
        #expect(try await assert("Continue"))
        #expect(try await !assert("Missing"))
        _ = await (await fixture.application.beginShutdown()).value
    }

    // MARK: Helpers

    struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let application: DaemonApplication
        let handler: DaemonOpenAPIHandler
    }

    static func request(
        batchID: String = UUID().uuidString.lowercased(),
        fixture: Fixture,
        steps: [String],
        secrets: [String: String]? = nil
    ) throws -> Operations.RunActionBatch.Input {
        let decoded = try steps.map {
            try JSONDecoder().decode(Components.Schemas.ActionBatchStep.self, from: Data($0.utf8))
        }
        return .init(
            headers: .init(xTrailProtocolVersion: DaemonWireProtocol.currentText),
            body: .json(.init(
                deviceId: fixture.device.deviceID.rawValue,
                clientKind: .test,
                clientInstanceId: "daemon-batch-tests",
                batchId: batchID,
                steps: decoded,
                secrets: secrets.map { .init(additionalProperties: $0) }
            ))
        )
    }

    static func ok(_ output: Operations.RunActionBatch.Output) throws -> Operations.RunActionBatch.Output.Ok {
        guard case let .ok(value) = output else {
            if case let .default(_, response) = output, let error = try? response.body.json.error {
                Issue.record("The batch failed: \(error.code.rawValue) \(error.message)")
            }
            throw CancellationError()
        }
        return value
    }

    static func failure(_ output: Operations.RunActionBatch.Output) throws -> Components.Schemas.TrailError {
        guard case let .default(_, response) = output else {
            Issue.record("The batch ran")
            throw CancellationError()
        }
        return try response.body.json.error
    }

    static func detail(_ output: Operations.ReadActionBatch.Output) throws -> Components.Schemas.ActionBatchDetail {
        guard case let .ok(response) = output else {
            Issue.record("The batch was not readable")
            throw CancellationError()
        }
        return try response.body.json.detail
    }

    static func json(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return (try? String(decoding: encoder.encode(value), as: UTF8.self)) ?? ""
    }

    static func makeFixture() throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "daemon-batch-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Batch iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "daemon-batch-boot",
            observedMonotonicNanoseconds: 100
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        let observation = PlatformPerceptionObservation(
            applicationID: applicationID,
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0, parentIndex: nil, role: .application, platformRole: "Application",
                    frameInScreenPoints: geometry.viewportInScreenPoints, enabled: true
                ),
                PlatformPerceptionNode(
                    index: 1, parentIndex: 0, role: .button, platformRole: "Button",
                    accessibilityIdentifier: "primary", label: "Continue",
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 44), enabled: true
                ),
            ]
        )
        let output = FakeOutputFixture(
            screen: geometry,
            screenshot: try PlatformScreenshot(
                png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13] + Array("IHDR".utf8) + [0, 0, 0, 200, 0, 0, 1, 144]),
                geometry: geometry,
                sha256: String(repeating: "a", count: 64)
            ),
            perceptionByApplicationID: [applicationID: observation]
        )
        let input = FakeInputFixture { action in
            var resolution = InputResolution(method: .explicitPoint)
            if case let .element(elementAction) = action {
                resolution = InputResolution(method: .nativeElement, target: elementAction.target)
            }
            return PlatformActionResult(resolution: resolution, resolutionNanoseconds: 10, dispatchNanoseconds: 20)
        }
        let adapter = FakeSessionAdapter(devices: [device], outputFixture: output, inputFixture: input)
        let application = DaemonApplication(runtimeService: try DaemonRuntimeService(
            daemonBootID: "daemon-batch",
            adapters: [adapter]
        ))
        return Fixture(
            device: device,
            adapter: adapter,
            application: application,
            handler: DaemonOpenAPIHandler(application: application)
        )
    }
}
