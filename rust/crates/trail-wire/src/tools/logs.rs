//! Logs: backfill, entries, sources, severities and JavaScript details.

use trail_api as api;
use trail_base::TrailResult;
use trail_diagnostics::{
    JavaScriptLogDetail, JavaScriptStackFrame, LogBackfillResult, LogBackfillScope, LogEntry,
    LogSeverity, LogSource,
};

use crate::core::{diagnostic, exact_int, metadata, wire_date};

same_names!(pub fn log_backfill_scope(api::LogBackfillScope) -> LogBackfillScope { Device, Application });
same_names!(pub fn log_backfill_scope_wire(LogBackfillScope) -> api::LogBackfillScope { Device, Application });
same_names!(pub fn log_source(api::LogSource) -> LogSource { System, Javascript });
same_names!(pub fn log_source_wire(LogSource) -> api::LogSource { System, Javascript });
same_names!(fn log_severity(LogSeverity) -> api::LogSeverity {
    Critical, Error, Warning, Notice, Info, Debug, Trace, Unknown,
});

pub fn log_backfill(
    source: &LogBackfillResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::LogBackfillResponse> {
    Ok(api::LogBackfillResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        scope: log_backfill_scope_wire(source.request.scope),
        application_id: source.request.application_id.clone(),
        limit: source.request.limit,
        lookback_seconds: source.request.lookback_seconds,
        coverage_start: source.coverage_start.map(|date| wire_date(date.into())),
        source: source.request.source.map(log_source_wire),
        entries: source.entries.iter().map(log_entry).collect(),
        truncated: source.truncated,
        dropped_line_count: source.dropped_line_count,
        diagnostics: source.diagnostics.iter().map(diagnostic).collect(),
        metadata: metadata(correlation_id, version),
    })
}

pub(crate) fn javascript_stack_frame(source: &JavaScriptStackFrame) -> api::JavaScriptStackFrame {
    api::JavaScriptStackFrame {
        function_name: source.function_name.clone(),
        url: source.url.clone(),
        line: source.line,
        column: source.column,
        internal: Some(source.is_internal),
    }
}

pub fn javascript_log_detail(source: &JavaScriptLogDetail) -> api::JavaScriptLogDetail {
    api::JavaScriptLogDetail {
        console_type: source.console_type.clone(),
        is_exception: source.is_exception,
        stack: source.stack.iter().map(javascript_stack_frame).collect(),
    }
}

pub fn log_entry(source: &LogEntry) -> api::LogEntry {
    api::LogEntry {
        raw: source.raw.clone(),
        source_timestamp: source.source_timestamp.clone(),
        source_level: source.source_level.clone(),
        severity: log_severity(source.severity),
        message: source.message.clone(),
        tag: source.tag.clone(),
        process: source.process.clone(),
        subsystem: source.subsystem.clone(),
        category: source.category.clone(),
        process_id: source.process_id,
        thread_id: source.thread_id,
        source: Some(log_source_wire(source.source)),
        javascript: source.javascript.as_ref().map(javascript_log_detail),
    }
}
