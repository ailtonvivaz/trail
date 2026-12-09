import Foundation
import TrailAPITypes

/// Crash collection: generated wire types → public models. Enums share raw values
/// with the contract; an unknown one is a protocol error, never guessed.
extension GeneratedModelMapper {
    static func crashSummary(_ source: Components.Schemas.CrashSummary) throws -> CrashSummary {
        try CrashSummary(
            id: source.id,
            deviceID: source.deviceId,
            applicationID: source.applicationId,
            processName: source.processName,
            processID: source.pid,
            processRole: crashEnum(source.processRole.rawValue, field: "processRole"),
            discovery: crashEnum(source.discovery.rawValue, field: "discovery"),
            kind: crashEnum(source.kind.rawValue, field: "kind"),
            completeness: crashEnum(source.completeness.rawValue, field: "completeness"),
            pendingReason: source.pendingReason.map { try crashEnum($0.rawValue, field: "pendingReason") },
            occurredAt: source.occurredAt,
            exception: source.exception.map(crashException),
            message: source.message,
            application: source.application.map { CrashApplicationInfo(version: $0.version, build: $0.build) },
            frames: source.frames.map(crashFrame)
        )
    }

    static func crashReport(_ source: Components.Schemas.CrashReport) throws -> CrashReport {
        try CrashReport(
            id: source.id,
            deviceID: source.deviceId,
            applicationID: source.applicationId,
            processName: source.processName,
            processID: source.pid,
            processRole: crashEnum(source.processRole.rawValue, field: "processRole"),
            discovery: crashEnum(source.discovery.rawValue, field: "discovery"),
            kind: crashEnum(source.kind.rawValue, field: "kind"),
            completeness: crashEnum(source.completeness.rawValue, field: "completeness"),
            pendingReason: source.pendingReason.map { try crashEnum($0.rawValue, field: "pendingReason") },
            occurredAt: source.occurredAt,
            exception: source.exception.map(crashException),
            message: source.message,
            crashedThread: source.crashedThread.map { thread in
                CrashThread(index: thread.index, name: thread.name, queue: thread.queue, frames: thread.frames.map(crashFrame))
            },
            exceptionFrames: source.exceptionFrames.map { $0.map(crashFrame) },
            javascriptFrames: source.javascriptFrames.map { frames in
                frames.map {
                    JavaScriptStackFrame(
                        functionName: $0.functionName, url: $0.url, line: $0.line, column: $0.column,
                        isInternal: $0._internal ?? false
                    )
                }
            },
            application: source.application.map { CrashApplicationInfo(version: $0.version, build: $0.build) },
            osVersion: source.osVersion,
            systemReportID: source.systemReportId,
            sources: try source.sources.map { item in
                CrashSource(
                    kind: try crashEnum(item.kind.rawValue, field: "sources.kind"),
                    reference: item.reference,
                    file: item.file,
                    excerpt: item.excerpt,
                    capturedAt: item.capturedAt,
                    systemReportID: item.systemReportId
                )
            }
        )
    }

    static func crashException(_ source: Components.Schemas.CrashException) -> CrashException {
        CrashException(
            type: source._type,
            signal: source.signal,
            subtype: source.subtype,
            codes: source.codes,
            termination: source.termination
        )
    }

    static func crashFrame(_ source: Components.Schemas.CrashFrame) -> CrashFrame {
        CrashFrame(
            index: source.index,
            image: source.image,
            symbol: source.symbol,
            symbolOffset: source.symbolOffset,
            imageOffset: source.imageOffset,
            file: source.file,
            line: source.line,
            raw: source.raw
        )
    }

    private static func crashEnum<Value: RawRepresentable>(
        _ rawValue: String,
        field: String
    ) throws -> Value where Value.RawValue == String {
        guard let value = Value(rawValue: rawValue) else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The daemon sent a crash value this client does not know.",
                details: [.init(key: "field", value: field), .init(key: "value", value: rawValue)]
            )
        }
        return value
    }
}
