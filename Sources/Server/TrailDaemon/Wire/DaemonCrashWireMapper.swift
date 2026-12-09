import Foundation
import TrailRuntime
import TrailTools
import TrailAPITypes

/// Crash collection ↔ wire.
///
/// The wire enums carry the same raw values as the TrailTools ones, so each maps by raw value;
/// a value the contract does not know is a contract bug, reported as `internal`, never guessed.
extension DaemonWireMapper {
    static func crashFilter(
        deviceID: DeviceID?,
        applicationID: String?,
        since: Date?,
        includeSystem: Bool?,
        limit: Int?
    ) -> DaemonCrashFilter {
        DaemonCrashFilter(
            deviceID: deviceID,
            applicationID: applicationID,
            since: since,
            includeSystem: includeSystem ?? false,
            limit: limit
        )
    }

    static func crashSummary(_ report: CrashReport) throws -> Components.Schemas.CrashSummary {
        let summary = CrashReportSummary(report)
        return try .init(
            id: summary.id,
            deviceId: summary.deviceID.rawValue,
            applicationId: summary.applicationID,
            processName: summary.processName,
            pid: summary.pid,
            processRole: crashEnum(summary.processRole.rawValue, field: "processRole"),
            discovery: crashEnum(summary.discovery.rawValue, field: "discovery"),
            kind: crashEnum(summary.kind.rawValue, field: "kind"),
            completeness: crashEnum(summary.completeness.rawValue, field: "completeness"),
            pendingReason: summary.pendingReason.map { try crashEnum($0.rawValue, field: "pendingReason") },
            occurredAt: summary.occurredAt,
            exception: summary.exception.map(crashException),
            message: summary.message,
            application: summary.application.map { .init(version: $0.version, build: $0.build) },
            frames: summary.frames.map(crashFrame)
        )
    }

    /// The summaries that map; one that does not (a contract bug) is left out with a debug log
    /// instead of failing the whole listing.
    static func crashSummaries(_ reports: [CrashReport]) -> [Components.Schemas.CrashSummary] {
        reports.compactMap { report in
            do {
                return try crashSummary(report)
            } catch {
                DaemonCrashMonitor.logger.debug(
                    "Crash left out of the listing: not representable on the wire",
                    ["crash": .id(report.id), "error": .error(error)]
                )
                return nil
            }
        }
    }

    static func crashReport(_ report: CrashReport) throws -> Components.Schemas.CrashReport {
        try .init(
            id: report.id,
            deviceId: report.deviceID.rawValue,
            applicationId: report.applicationID,
            processName: report.processName,
            pid: report.pid,
            processRole: crashEnum(report.processRole.rawValue, field: "processRole"),
            discovery: crashEnum(report.discovery.rawValue, field: "discovery"),
            kind: crashEnum(report.kind.rawValue, field: "kind"),
            completeness: crashEnum(report.completeness.rawValue, field: "completeness"),
            pendingReason: report.pendingReason.map { try crashEnum($0.rawValue, field: "pendingReason") },
            occurredAt: report.occurredAt,
            exception: report.exception.map(crashException),
            message: report.message,
            crashedThread: try report.crashedThread.map { thread in
                .init(
                    index: thread.index,
                    name: thread.name,
                    queue: thread.queue,
                    frames: thread.frames.map(crashFrame)
                )
            },
            exceptionFrames: report.exceptionFrames.map { $0.map(crashFrame) },
            javascriptFrames: report.javascriptFrames.map { frames in
                frames.map {
                    .init(
                        functionName: $0.functionName, url: $0.url, line: $0.line, column: $0.column,
                        _internal: $0.isInternal
                    )
                }
            },
            application: report.application.map { .init(version: $0.version, build: $0.build) },
            osVersion: report.osVersion,
            systemReportId: report.systemReportID,
            sources: try report.sources.map { source in
                .init(
                    kind: try crashEnum(source.kind.rawValue, field: "sources.kind"),
                    reference: source.reference,
                    file: source.file,
                    excerpt: source.excerpt,
                    capturedAt: source.capturedAt,
                    systemReportId: source.systemReportID
                )
            }
        )
    }

    static func crashException(_ source: CrashException) -> Components.Schemas.CrashException {
        .init(
            _type: source.type,
            signal: source.signal,
            subtype: source.subtype,
            codes: source.codes,
            termination: source.termination
        )
    }

    /// An image offset beyond Int64 (read from an untrusted report) is left out, never a failure.
    static func crashFrame(_ source: CrashFrame) -> Components.Schemas.CrashFrame {
        .init(
            index: source.index,
            image: source.image,
            symbol: source.symbol,
            symbolOffset: source.symbolOffset,
            imageOffset: source.imageOffset.flatMap { Int64(exactly: $0) },
            file: source.file,
            line: source.line,
            raw: source.raw
        )
    }

    /// `.created`/`.updated` for the observation stream's `devices.crash`.
    static func crashChangeName(_ change: CrashAssemblerChange) -> String {
        switch change {
        case .created: "created"
        case .updated: "updated"
        }
    }

    private static func crashEnum<Value: RawRepresentable>(
        _ rawValue: String,
        field: String
    ) throws -> Value where Value.RawValue == String {
        guard let value = Value(rawValue: rawValue) else {
            throw TrailError(
                code: .internal,
                message: "A crash value is not in the wire contract.",
                details: [.init(key: "field", value: field), .init(key: "value", value: rawValue)]
            )
        }
        return value
    }
}
