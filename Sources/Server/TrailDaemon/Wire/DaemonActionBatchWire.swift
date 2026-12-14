import Foundation
import OpenAPIRuntime
import TrailAPITypes
import TrailLogging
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
        var steps: [ActionPlanStep] = []
        for (index, object) in objects.enumerated() {
            let decoded: ToolCallStep
            do {
                decoded = try ToolCallDecoder.decode(
                    object,
                    index: index,
                    values: secrets,
                    variableArguments: ToolCallDecoder.batchVariableArguments
                )
            } catch {
                throw refusal(error)
            }
            do {
                steps.append(try planStep(decoded, request: request))
            } catch let error as TrailError {
                var details = error.details.filter { $0.key != "step" && $0.key != "tool" }
                details.insert(.init(key: "step", value: String(index + 1)), at: 0)
                details.insert(.init(key: "tool", value: decoded.tool), at: 1)
                throw TrailError(
                    code: error.code,
                    message: "Step \(index + 1) (\(decoded.tool)): \(error.message)",
                    retryable: error.retryable,
                    details: details
                )
            }
        }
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

    static func refusal(_ error: ToolCallError) -> TrailError {
        var details: [TrailErrorDetail] = [.init(key: "step", value: String(error.step + 1))]
        if let tool = error.tool { details.append(.init(key: "tool", value: tool)) }
        if let field = error.field { details.append(.init(key: "field", value: field)) }
        return TrailError(code: .invalidArgument, message: error.description, details: details)
    }

    /// The step as the runtime runs it, mapped by the single call's own wire mapper.
    static func planStep(_ step: ToolCallStep, request: Components.Schemas.ActionBatchRequest) throws -> ActionPlanStep {
        let call: ActionPlanStep.Call
        switch step.call {
        case let .input(input):
            let mapped = try DaemonWireMapper.inputActionRequest(.init(
                deviceId: request.deviceId,
                clientKind: request.clientKind,
                clientInstanceId: request.clientInstanceId,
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
                deviceId: request.deviceId,
                clientKind: request.clientKind,
                clientInstanceId: request.clientInstanceId,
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
                request: (request.deviceId, request.clientKind, request.clientInstanceId)
            ))
        case let .scroll(scroll):
            call = .scroll(try DaemonWireMapper.scrollRequest(.init(
                deviceId: request.deviceId,
                clientKind: request.clientKind,
                clientInstanceId: request.clientInstanceId,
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

    /// The value with every secret hidden, wherever a step put it (a field read back, a message).
    ///
    /// Only string values are masked, never keys, numbers or the JSON around them, so a short
    /// secret cannot break the structure. A field of fixed vocabulary (an enum, a date) that only
    /// happens to contain a secret is put back as it was when it no longer decodes: its value is
    /// the schema's, not the secret's.
    static func masked<Value: Codable>(_ value: Value, _ mask: SecretMask) throws -> Value {
        guard !mask.isEmpty else { return value }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let original = try JSONSerialization.jsonObject(with: try encoder.encode(value), options: [.fragmentsAllowed])
        var tree = MaskedJSON.mask(original, mask)
        for _ in 0..<64 {
            let data = try JSONSerialization.data(withJSONObject: tree, options: [.fragmentsAllowed])
            do {
                return try decoder.decode(Value.self, from: data)
            } catch let error as DecodingError {
                guard let path = MaskedJSON.path(of: error),
                      let restored = MaskedJSON.restore(tree, from: original, at: path)
                else { throw error }
                maskingLogger.debug("Batch masking kept a fixed-vocabulary field as it was", [
                    "path": .private(path.map(\.stringValue).joined(separator: ".")),
                ])
                tree = restored
            }
        }
        throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Masking the batch answer did not converge."))
    }
}

private let maskingLogger = TrailLogger(.daemon, "action-batch")

/// String leaves of a JSON tree, masked one by one.
enum MaskedJSON {
    static func mask(_ node: Any, _ mask: SecretMask) -> Any {
        switch node {
        case let text as String:
            mask.apply(text)
        case let object as [String: Any]:
            object.mapValues { Self.mask($0, mask) }
        case let array as [Any]:
            array.map { Self.mask($0, mask) }
        default:
            node
        }
    }

    static func path(of error: DecodingError) -> [any CodingKey]? {
        switch error {
        case let .dataCorrupted(context), let .typeMismatch(_, context), let .valueNotFound(_, context):
            context.codingPath
        case .keyNotFound:
            nil
        @unknown default:
            nil
        }
    }

    /// `tree` with the leaf at `path` taken from `original`; nil when that leaf was not changed by
    /// masking, so putting it back would not help.
    static func restore(_ tree: Any, from original: Any, at path: [any CodingKey]) -> Any? {
        guard let key = path.first else {
            guard let masked = tree as? String, let source = original as? String, masked != source else { return nil }
            return source
        }
        let rest = Array(path.dropFirst())
        if var object = tree as? [String: Any], let source = original as? [String: Any],
           let child = object[key.stringValue], let sourceChild = source[key.stringValue]
        {
            guard let replaced = restore(child, from: sourceChild, at: rest) else { return nil }
            object[key.stringValue] = replaced
            return object
        }
        if var array = tree as? [Any], let source = original as? [Any], let index = key.intValue,
           array.indices.contains(index), source.indices.contains(index)
        {
            guard let replaced = restore(array[index], from: source[index], at: rest) else { return nil }
            array[index] = replaced
            return array
        }
        return nil
    }
}
