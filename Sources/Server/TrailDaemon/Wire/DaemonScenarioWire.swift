import Foundation
import OpenAPIRuntime
import TrailRuntime
import TrailWorkspace
import TrailAPITypes
import TrailToolCalls

/// Wire shapes of the Scenario routes and the `scenarioRun` topic.
enum DaemonScenarioWire {
    static func diagnostics(_ failure: ScenarioValidationFailure?) -> [Components.Schemas.ScenarioDiagnostic] {
        (failure?.diagnostics ?? []).map { diagnostic in
            .init(
                line: diagnostic.position.line,
                column: diagnostic.position.column,
                path: diagnostic.path,
                code: Components.Schemas.ScenarioDiagnosticCode(rawValue: diagnostic.code.rawValue) ?? .invalidValue,
                message: diagnostic.message,
                limit: diagnostic.limit.flatMap { limit in
                    Components.Schemas.ScenarioLimit.KindPayload(rawValue: limit.kind.rawValue)
                        .map { .init(kind: $0, maximum: limit.maximum) }
                }
            )
        }
    }

    static func summary(_ scenario: Scenario) throws -> Components.Schemas.ScenarioSummary {
        try .init(
            name: scenario.name,
            app: scenario.app,
            platform: scenario.platform.map(platform),
            steps: scenario.steps.count,
            erasesDataFor: scenario.erasesDataFor,
            variables: scenario.vars.map { variable in
                .init(
                    name: variable.name,
                    required: variable.defaultValue == nil,
                    secret: variable.secret,
                    hasDefault: variable.defaultValue != nil,
                    defaultValue: variable.secret ? nil : variable.defaultValue
                )
            },
            stepCalls: scenario.steps.enumerated().map { index, step in
                try .init(
                    index: index,
                    title: step.title,
                    tool: step.tool,
                    summary: step.summary,
                    arguments: arguments(step.arguments),
                    source: step.source,
                    line: step.position?.line,
                    column: step.position?.column
                )
            }
        )
    }

    /// The arguments as the generated free-form object.
    static func arguments(_ arguments: [String: ToolCallValue]) throws -> Components.Schemas.ScenarioStepArguments {
        try JSONDecoder().decode(Components.Schemas.ScenarioStepArguments.self, from: JSONEncoder().encode(arguments))
    }

    static func validation(
        _ result: Result<Scenario, ScenarioValidationFailure>,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) throws -> Components.Schemas.ScenarioValidationResponse {
        switch result {
        case let .success(scenario):
            try .init(
                valid: true,
                diagnostics: [],
                summary: summary(scenario),
                metadata: DaemonWireMapper.metadata(correlationID: correlationID, protocolVersion: protocolVersion)
            )
        case let .failure(failure):
            .init(
                valid: false,
                diagnostics: diagnostics(failure),
                summary: nil,
                metadata: DaemonWireMapper.metadata(correlationID: correlationID, protocolVersion: protocolVersion)
            )
        }
    }

    /// `directory` is for a client on this Mac: the topic and a paired device go without it.
    static func runResponse(
        _ run: ScenarioRun,
        directory: URL?,
        correlationID: String,
        protocolVersion: ProtocolVersion
    ) throws -> Components.Schemas.ScenarioRunResponse {
        try .init(
            run: self.run(run),
            runDirectory: directory?.path,
            metadata: DaemonWireMapper.metadata(correlationID: correlationID, protocolVersion: protocolVersion)
        )
    }

    static func run(_ run: ScenarioRun) throws -> Components.Schemas.ScenarioRun {
        try .init(
            id: run.id,
            scenario: .init(name: run.scenario.name, fileName: run.scenario.fileName, sha256: run.scenario.sha256),
            device: .init(id: run.device.id, platform: platform(run.device.platform), name: run.device.name),
            app: run.app,
            startedBy: run.startedBy.map {
                .init(
                    clientKind: Components.Schemas.ClientKind(rawValue: $0.clientKind.rawValue) ?? .unknown,
                    clientName: $0.clientName
                )
            },
            startedAt: run.startedAt,
            finishedAt: run.finishedAt,
            verdict: Components.Schemas.ScenarioRunVerdict(rawValue: run.verdict.rawValue) ?? .failed,
            error: run.error.map { .init(code: $0.code, message: $0.message) },
            steps: run.steps.map(step)
        )
    }

    static func step(_ step: ScenarioRunStep) throws -> Components.Schemas.ScenarioRunStep {
        try .init(
            index: step.index,
            title: step.title,
            tool: step.tool,
            summary: step.summary,
            arguments: step.arguments.map(arguments),
            source: step.source,
            line: step.line,
            column: step.column,
            verdict: Components.Schemas.ScenarioRunStepVerdict(rawValue: step.verdict.rawValue) ?? .failed,
            code: step.code,
            message: step.message,
            durationMilliseconds: step.durationMilliseconds.map { Int64(clamping: $0) },
            effectUncertain: step.effectUncertain,
            resolved: step.resolved.map { resolved in
                .init(
                    point: resolved.point.map { .init(x: $0.x, y: $0.y) },
                    frameInScreenPoints: resolved.frameInScreenPoints.map {
                        .init(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
                    }
                )
            },
            evidence: step.evidence.map { .init(screenshot: $0.screenshot, snapshot: $0.snapshot, error: $0.error) }
        )
    }

    /// The Scenario's steps with the Run's values, each mapped like its own call.
    static func plan(
        _ scenario: Scenario,
        values: [String: String],
        client: DaemonActionBatchWire.Client
    ) throws -> ActionPlan {
        let decoded: [ToolCallStep]
        do {
            decoded = try scenario.decodedSteps(values: values)
        } catch {
            throw DaemonActionBatchWire.refusal(error)
        }
        return ActionPlan(steps: try DaemonActionBatchWire.planSteps(decoded, client: client))
    }

    static func platform(_ platform: DevicePlatform) -> Components.Schemas.DevicePlatform {
        switch platform {
        case .iOS: .ios
        case .android: .android
        }
    }

    /// The schema document as the generated free-form object.
    static func schema() throws -> Components.Schemas.ScenarioSchemaResponse {
        try JSONDecoder().decode(Components.Schemas.ScenarioSchemaResponse.self, from: ScenarioSchema.json())
    }
}
