//! Crash collection to the wire. The wire enums carry the same raw values as the domain ones.

use std::time::SystemTime;

use trail_api as api;
use trail_base::DeviceId;
use trail_daemon_services::DaemonCrashFilter;
use trail_diagnostics::{
    CrashAssemblerChange, CrashCompleteness, CrashDiscovery, CrashException, CrashFrame, CrashKind,
    CrashPendingReason, CrashProcessRole, CrashReport, CrashReportSummary, CrashSource,
    CrashSourceKind,
};

use crate::core::wire_date;
use crate::tools::logs::javascript_stack_frame;

same_names!(fn process_role(CrashProcessRole) -> api::CrashProcessRole { Application, System });
same_names!(fn discovery(CrashDiscovery) -> api::CrashDiscovery { Live, History });
same_names!(fn kind(CrashKind) -> api::CrashKind {
    Signal, ObjcException, SwiftFatal, JavaException, NativeSignal, Anr, JsFatal, Unknown,
});
same_names!(fn completeness(CrashCompleteness) -> api::CrashCompleteness { Provisional, Complete });
same_names!(fn pending_reason(CrashPendingReason) -> api::CrashPendingReason {
    AwaitingSystemReport, SystemReportNotFound,
});
same_names!(fn source_kind(CrashSourceKind) -> api::CrashSourceKind {
    ProcessExit, ProcessLog, SystemReport, CrashBuffer, Dropbox, Tombstone,
});

pub fn crash_filter(
    device_id: Option<DeviceId>,
    application_id: Option<String>,
    since: Option<SystemTime>,
    include_system: Option<bool>,
    limit: Option<i64>,
) -> DaemonCrashFilter {
    DaemonCrashFilter {
        device_id,
        application_id,
        since,
        include_system: include_system.unwrap_or(false),
        limit,
    }
}

pub fn crash_summary(report: &CrashReport) -> api::CrashSummary {
    let summary = CrashReportSummary::new(report);
    api::CrashSummary {
        device_id: summary.device_id.as_str().to_owned(),
        id: summary.id,
        application_id: summary.application_id,
        process_name: summary.process_name,
        pid: summary.pid.map(Into::into),
        process_role: process_role(summary.process_role),
        discovery: discovery(summary.discovery),
        kind: kind(summary.kind),
        completeness: completeness(summary.completeness),
        pending_reason: summary.pending_reason.map(pending_reason),
        occurred_at: wire_date(summary.occurred_at.into()),
        exception: summary.exception.as_ref().map(crash_exception),
        message: summary.message,
        application: summary.application.map(|application| api::CrashApplicationInfo {
            version: application.version,
            build: application.build,
        }),
        frames: summary.frames.iter().map(crash_frame).collect(),
    }
}

pub fn crash_summaries(reports: &[CrashReport]) -> Vec<api::CrashSummary> {
    reports.iter().map(crash_summary).collect()
}

pub fn crash_report(report: &CrashReport) -> api::CrashReport {
    let frames = |frames: &[CrashFrame]| frames.iter().map(crash_frame).collect::<Vec<_>>();
    api::CrashReport {
        id: report.id.clone(),
        device_id: report.device_id.as_str().to_owned(),
        application_id: report.application_id.clone(),
        process_name: report.process_name.clone(),
        pid: report.pid.map(Into::into),
        process_role: process_role(report.process_role),
        discovery: discovery(report.discovery),
        kind: kind(report.kind),
        completeness: completeness(report.completeness),
        pending_reason: report.pending_reason.map(pending_reason),
        occurred_at: wire_date(report.occurred_at.into()),
        exception: report.exception.as_ref().map(crash_exception),
        message: report.message.clone(),
        crashed_thread: report.crashed_thread.as_ref().map(|thread| api::CrashThread {
            index: thread.index,
            name: thread.name.clone(),
            queue: thread.queue.clone(),
            frames: frames(&thread.frames),
        }),
        exception_frames: report.exception_frames.as_deref().map(frames),
        javascript_frames: report
            .javascript_frames
            .as_ref()
            .map(|frames| frames.iter().map(javascript_stack_frame).collect()),
        application: report.application.as_ref().map(|application| {
            api::CrashApplicationInfo {
                version: application.version.clone(),
                build: application.build.clone(),
            }
        }),
        os_version: report.os_version.clone(),
        system_report_id: report.system_report_id.clone(),
        sources: report.sources.iter().map(crash_source).collect(),
    }
}

fn crash_source(source: &CrashSource) -> api::CrashSource {
    api::CrashSource {
        kind: source_kind(source.kind),
        reference: source.reference.clone(),
        file: source.file.clone(),
        excerpt: source.excerpt.clone(),
        captured_at: wire_date(source.captured_at.into()),
        system_report_id: source.system_report_id.clone(),
    }
}

pub fn crash_exception(source: &CrashException) -> api::CrashException {
    api::CrashException {
        r#type: source.exception_type.clone(),
        signal: source.signal.clone(),
        subtype: source.subtype.clone(),
        codes: source.codes.clone(),
        termination: source.termination.clone(),
    }
}

/// An image offset beyond `i64` (read from an untrusted report) is left out, never a failure.
pub fn crash_frame(source: &CrashFrame) -> api::CrashFrame {
    api::CrashFrame {
        index: source.index,
        image: source.image.clone(),
        symbol: source.symbol.clone(),
        symbol_offset: source.symbol_offset,
        image_offset: source
            .image_offset
            .and_then(|offset| i64::try_from(offset).ok()),
        file: source.file.clone(),
        line: source.line,
        raw: source.raw.clone(),
    }
}

/// `created` or `updated`, for the observation stream's `devices.crash`.
pub fn crash_change_name(change: &CrashAssemblerChange) -> &'static str {
    match change {
        CrashAssemblerChange::Created(_) => "created",
        CrashAssemblerChange::Updated(_) => "updated",
    }
}
