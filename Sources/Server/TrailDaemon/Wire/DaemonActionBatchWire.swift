import Foundation
import OpenAPIRuntime
import TrailAPITypes
import TrailRuntime
import TrailToolCalls

/// The batch between the wire and the runtime: each tool call becomes the wire request of its own
/// call and goes through the same mapper as that call (limits, `@eN` from the reader's table), and the
/// plan's result comes back masked.
enum DaemonActionBatchWire {
    static let maximumSteps = 20
    static let maximumStepBytes = 16 * 1024
    static let maximumSecrets = 32

    /// What a batch request becomes once every step is checked; nothing has run.
    struct Validated: Sendable {
        let plan: ActionPlan
        let mask: SecretMask
    }

    // MARK: Request

    /// Reads and checks every step. Must run inside `AgentScreenReferences.$reader` so `@eN` resolves
    /// against what this reader was shown.
    static func validate(_ request: Components.Schemas.ActionBatchRequest) throws -> Validated {
        guard (1 ... maximumSteps).contains(request.steps.count) else {
            throw TrailError(
                code: .invalidArgument,
                message: "A batch has 1 to \(maximumSteps) steps; split a longer flow into several batches.",
                details: [.init(key: "field", value: "steps")]
            )
        }
        let stepsData: Data
        do {
            stepsData = try JSONEncoder().encode(request.steps)
        } catch {
            throw TrailError(code: .invalidArgument, message: "The steps are not JSON.")
        }
        guard stepsData.count <= maximumStepBytes else {
            throw TrailError(
                code: .invalidArgument,
                message: "The steps take \(stepsData.count) bytes; a batch takes at most \(maximumStepBytes).",
                details: [.init(key: "field", value: "steps")]
            )
        }
        let secrets = request.secrets?.additionalProperties ?? [:]
        guard secrets.count <= maximumSecrets else {
            throw TrailError(code: .invalidArgument, message: "A batch takes at most \(maximumSecrets) secrets.")
        }
        let objects: [[String: ToolCallValue]]
        do {
            objects = try JSONDecoder().decode([[String: ToolCallValue]].self, from: stepsData)
        } catch {
            throw TrailError(code: .invalidArgument, message: "Each step is an object with one tool key.")
        }
        try requireNoNavigationWithVariables(objects)
        var decoded: [ToolCallStep] = []
        for (index, object) in objects.enumerated() {
            do {
                decoded.append(try ToolCallDecoder.decode(
                    object,
                    index: index,
                    values: secrets,
                    variableArguments: ToolCallDecoder.batchVariableArguments
                ))
            } catch {
                throw refusal(error)
            }
        }
        let steps = try planSteps(decoded, client: Client(request))
        return Validated(plan: ActionPlan(steps: steps), mask: SecretMask(secrets: secrets.values))
    }

    /// A batch that opens a URL never fills `${NAME}`: the page it opens could be anyone's, and the
    /// value typed into it would leave the device.
    static func requireNoNavigationWithVariables(_ objects: [[String: ToolCallValue]]) throws {
        let usesVariables = objects.contains { !TrailToolCallVariableNames.names(in: $0).isEmpty }
        guard usesVariables, let index = objects.firstIndex(where: { $0["open_url"] != nil }) else { return }
        throw TrailError(
            code: .invalidArgument,
            message: "Step \(index + 1) (open_url): a batch that opens a URL cannot use ${NAME}; open it in its own call first.",
            details: [.init(key: "step", value: String(index + 1)), .init(key: "tool", value: "open_url")]
        )
    }

    /// The client a plan's requests are built for, as a single call carries it.
    struct Client: Sendable {
        let deviceID: String
        let kind: Components.Schemas.ClientKind
        let instanceID: String

        init(deviceID: String, kind: Components.Schemas.ClientKind, instanceID: String) {
            self.deviceID = deviceID
            self.kind = kind
            self.instanceID = instanceID
        }

        init(_ request: Components.Schemas.ActionBatchRequest) {
            self.init(deviceID: request.deviceId, kind: request.clientKind, instanceID: request.clientInstanceId)
        }
    }

    /// Each decoded step as the runtime runs it; a step its own call would refuse names itself.
    static func planSteps(_ decoded: [ToolCallStep], client: Client) throws -> [ActionPlanStep] {
        try decoded.map { step in
            do {
                return try planStep(step, client: client)
            } catch let error as TrailError {
                var details = error.details.filter { $0.key != "step" && $0.key != "tool" }
                details.insert(.init(key: "step", value: String(step.index + 1)), at: 0)
                details.insert(.init(key: "tool", value: step.tool), at: 1)
                throw TrailError(
                    code: error.code,
                    message: "Step \(step.index + 1) (\(step.tool)): \(error.message)",
                    retryable: error.retryable,
                    details: details
                )
            }
        }
    }

    static func refusal(_ error: ToolCallError) -> TrailError {
        var details: [TrailErrorDetail] = [.init(key: "step", value: String(error.step + 1))]
        if let tool = error.tool { details.append(.init(key: "tool", value: tool)) }
        if let field = error.field { details.append(.init(key: "field", value: field)) }
        return TrailError(code: .invalidArgument, message: error.description, details: details)
    }

    /// The step as the runtime runs it, mapped by the single call's own wire mapper.
    static func planStep(_ step: ToolCallStep, client: Client) throws -> ActionPlanStep {
        let call: ActionPlanStep.Call
        switch step.call {
        case let .input(input):
            let mapped = try DaemonWireMapper.inputActionRequest(.init(
                deviceId: client.deviceID,
                clientKind: client.kind,
                clientInstanceId: client.instanceID,
                actionId: UUID().uuidString.lowercased(),
                action: input.action,
                completion: input.completion ?? dispatch,
                scrollIntoView: input.scrollIntoView,
                expectScreenReader: input.expectScreenReader
            ))
            call = .input(
                action: mapped.action,
                completion: input.completion == nil ? nil : mapped.completion,
                scrollIntoView: mapped.scrollIntoView,
                expectScreenReader: mapped.expectScreenReader
            )
        case let .wait(wait):
            call = .wait(try DaemonWireMapper.synchronizationWaitRequest(.init(
                deviceId: client.deviceID,
                clientKind: client.kind,
                clientInstanceId: client.instanceID,
                applicationId: wait.applicationID,
                policy: wait.policy,
                element: wait.element
            )))
        case let .assertElement(assertion):
            call = .assertElement(try assertionRequest(
                element: assertion.element,
                applicationID: assertion.applicationID,
                timeoutMilliseconds: assertion.timeoutMilliseconds,
                pollIntervalMilliseconds: assertion.pollIntervalMilliseconds,
                request: (client.deviceID, client.kind, client.instanceID)
            ))
        case let .scroll(scroll):
            call = .scroll(try DaemonWireMapper.scrollRequest(.init(
                deviceId: client.deviceID,
                clientKind: client.kind,
                clientInstanceId: client.instanceID,
                applicationId: scroll.applicationID,
                until: scroll.until,
                direction: scroll.direction,
                within: scroll.within,
                maxSwipes: scroll.maxSwipes,
                timeoutMs: scroll.timeoutMilliseconds,
                expectScreenReader: scroll.expectScreenReader
            )))
        case let .application(application):
            call = .application(try applicationOperation(application))
        }
        return ActionPlanStep(
            index: step.index,
            tool: step.tool,
            id: step.id,
            title: step.title,
            summary: step.summary,
            timeoutMilliseconds: step.timeoutMilliseconds.map { UInt64($0) },
            call: call
        )
    }

    /// An element wait whose unmet condition is a failed assertion; the same request the
    /// assertion route builds.
    static func assertionRequest(
        element: Components.Schemas.ElementWaitCondition,
        applicationID: String?,
        timeoutMilliseconds: Int?,
        pollIntervalMilliseconds: Int?,
        request: (deviceID: String, kind: Components.Schemas.ClientKind, instanceID: String)
    ) throws -> TrailRuntime.SynchronizationWaitRequest {
        let timeout = timeoutMilliseconds ?? ToolCallDefaults.synchronizationTimeoutMilliseconds
        return try DaemonWireMapper.synchronizationWaitRequest(.init(
            deviceId: request.deviceID,
            clientKind: request.kind,
            clientInstanceId: request.instanceID,
            applicationId: applicationID,
            policy: .init(
                mode: .element,
                applicationId: applicationID,
                timeoutMilliseconds: timeout,
                pollIntervalMilliseconds: pollIntervalMilliseconds ?? min(ToolCallDefaults.pollIntervalMilliseconds, timeout),
                quietWindowMilliseconds: min(ToolCallDefaults.quietWindowMilliseconds, timeout)
            ),
            element: element
        ))
    }

    static let dispatch = Components.Schemas.InputCompletionPolicy(
        mode: .dispatch,
        timeoutMilliseconds: ToolCallDefaults.synchronizationTimeoutMilliseconds,
        pollIntervalMilliseconds: ToolCallDefaults.pollIntervalMilliseconds,
        quietWindowMilliseconds: ToolCallDefaults.quietWindowMilliseconds
    )

    static func applicationOperation(_ source: ToolCallApplication) throws -> ActionPlanApplicationOperation {
        switch source.operation {
        case .launch:
            return .launch(source.applicationID, ApplicationLaunchOptions(relaunch: source.relaunch ?? false, arguments: source.arguments ?? []))
        case .activate:
            return .activate(source.applicationID)
        case .terminate:
            return .terminate(source.applicationID)
        case .uninstall:
            guard let applicationID = source.applicationID else {
                throw TrailError(code: .invalidArgument, message: "uninstall needs applicationId.", details: [.init(key: "field", value: "applicationId")])
            }
            return .uninstall(applicationID)
        case .reset:
            return .reset(source.applicationID)
        case .clearData:
            return .clearData(source.applicationID)
        case .openUrl:
            guard let text = source.url, let url = URL(string: text), url.scheme != nil else {
                throw TrailError(code: .invalidArgument, message: "url is an absolute URL.", details: [.init(key: "field", value: "url")])
            }
            return .openURL(url)
        case .select, .install:
            throw TrailError(code: .invalidArgument, message: "\(source.operation.rawValue) cannot run in a batch.")
        }
    }

    // MARK: Result

    static func result(
        _ source: ActionPlanResult,
        batchID: String,
        deviceID: DeviceID,
        correlationID: String,
        protocolVersion: ProtocolVersion,
        projection: Components.Schemas.PerceptionProjection
    ) throws -> Components.Schemas.ActionBatchResult {
        try .init(
            batchId: batchID,
            deviceId: deviceID.rawValue,
            verdict: verdict(source.verdict),
            startedAt: source.startedAt,
            finishedAt: source.finishedAt,
            stoppedAt: source.stoppedAt,
            steps: source.steps.map { step in
                .init(
                    index: step.index,
                    id: step.id,
                    title: step.title,
                    tool: step.tool,
                    summary: step.summary,
                    verdict: stepVerdict(step.verdict),
                    code: step.code,
                    message: step.message,
                    durationMilliseconds: step.durationMilliseconds.map { Int64(clamping: $0) },
                    effectUncertain: step.effectUncertain ? true : nil,
                    note: step.note
                )
            },
            synchronization: source.synchronization.map {
                try DaemonWireMapper.synchronizationWaitResponse(
                    $0,
                    correlationID: correlationID,
                    protocolVersion: protocolVersion,
                    perceptionProjection: projection
                ).result
            }
        )
    }

    static func detail(
        _ source: ActionPlanResult,
        batchID: String,
        deviceID: DeviceID,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) throws -> Components.Schemas.ActionBatchDetail {
        try .init(
            result: result(
                source,
                batchID: batchID,
                deviceID: deviceID,
                correlationID: correlationID,
                protocolVersion: protocolVersion,
                projection: .canonical
            ),
            steps: source.steps.compactMap { step in
                guard let detail = step.detail else { return nil }
                var wire = Components.Schemas.ActionBatchStepDetail(index: step.index)
                switch detail {
                case let .input(receipt):
                    wire.receipt = try DaemonWireMapper.inputActionResponse(
                        receipt,
                        correlationID: correlationID,
                        protocolVersion: protocolVersion
                    ).receipt
                case let .synchronization(synchronization):
                    wire.synchronization = try synchronizationResult(synchronization, correlationID, protocolVersion)
                case let .scroll(scroll):
                    let response = try DaemonWireMapper.scrollResponse(
                        scroll,
                        deviceID: deviceID,
                        correlationID: correlationID,
                        protocolVersion: protocolVersion
                    )
                    wire.scroll = response.scroll
                    wire.element = response.element
                case let .application(receipt, settled):
                    wire.applicationOperation = Components.Schemas.ApplicationOperation(rawValue: receipt.operation.rawValue)
                    wire.applicationId = receipt.applicationID
                    wire.synchronization = try settled.map { try synchronizationResult($0, correlationID, protocolVersion) }
                }
                return wire
            }
        )
    }

    static func synchronizationResult(
        _ source: TrailRuntime.SynchronizationResult,
        _ correlationID: String,
        _ protocolVersion: ProtocolVersion
    ) throws -> Components.Schemas.SynchronizationResult {
        try DaemonWireMapper.synchronizationWaitResponse(
            source,
            correlationID: correlationID,
            protocolVersion: protocolVersion
        ).result
    }

    static func verdict(_ source: ActionPlanResult.Verdict) -> Components.Schemas.ActionBatchVerdict {
        switch source {
        case .running: .running
        case .passed: .passed
        case .failed: .failed
        case .cancelled: .cancelled
        }
    }

    static func stepVerdict(_ source: ActionPlanStepResult.Verdict) -> Components.Schemas.ActionBatchStepVerdict {
        switch source {
        case .pending: .pending
        case .running: .running
        case .passed: .passed
        case .failed: .failed
        case .skipped: .skipped
        }
    }
}
