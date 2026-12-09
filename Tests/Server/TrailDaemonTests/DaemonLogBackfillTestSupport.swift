import TrailRuntime
import TrailTools

/// Captures the concrete request/context a daemon log fake receives without leaking a provider
/// implementation into production targets.
struct DaemonLogBackfillObservation: Sendable {
    let request: LogBackfillRequest
    let context: ToolSessionContext
}

actor DaemonLogBackfillProbe {
    private var latest: DaemonLogBackfillObservation?

    func record(request: LogBackfillRequest, context: ToolSessionContext) {
        latest = DaemonLogBackfillObservation(request: request, context: context)
    }

    func observation() -> DaemonLogBackfillObservation? {
        latest
    }
}

func daemonTestLogEntry(
    raw: String,
    severity: LogSeverity = .info,
    message: String = "message"
) -> LogEntry {
    LogEntry(
        raw: raw,
        severity: severity,
        sourceTimestamp: "2026-08-02T00:00:00Z",
        sourceLevel: "info",
        message: message,
        tag: "Trail",
        process: "Trail Runner",
        subsystem: "app.vivaz.trail",
        category: "test",
        processID: 123,
        threadID: 456
    )
}
