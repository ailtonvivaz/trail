//! Reads an iOS `.ips` (the host's ReportCrash for a Simulator process, or the one the device
//! itself writes for a physical iPhone; the format is the same and the coalition is optional):
//! line 1 is a JSON header, the rest one JSON payload. Fields are copied as written; the only
//! reading is which kind of crash the explicit fields say it was.

use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use chrono::{Days, NaiveDate};
use serde::Deserialize;
use serde::de::DeserializeOwned;
use serde_json::Value;
use trail_diagnostics::{
    CrashApplicationInfo, CrashAttachment, CrashException, CrashFrame, CrashKind, CrashProcessRole, CrashSource,
    CrashSourceKind, CrashSystemReport, CrashThread,
};

/// One `.ips` crash report, as read.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosCrashReport {
    /// The Simulator the process ran in, from `coalitionName`. `None` for a host process and for
    /// every report of a physical device (no coalition of a Simulator).
    pub simulator_udid: Option<String>,
    pub report: CrashSystemReport,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, thiserror::Error)]
pub enum IosCrashReportFailure {
    #[error("The file is not a crash report.")]
    NotAReport,
    #[error("The report is not of a process crash.")]
    NotACrash { bug_type: Option<String> },
    #[error("The crash report lacks a field.")]
    MissingField(&'static str),
}

#[derive(Debug, Clone, Copy, Default)]
pub struct IosCrashReportParser;

#[derive(Deserialize)]
struct Header {
    bug_type: Option<String>,
    incident_id: Option<String>,
    #[serde(rename = "bundleID")]
    bundle_id: Option<String>,
    name: Option<String>,
    app_version: Option<String>,
    build_version: Option<String>,
    is_first_party: Option<i64>,
    timestamp: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Payload {
    #[serde(rename = "bug_type")]
    bug_type: Option<String>,
    incident: Option<String>,
    pid: Option<i32>,
    proc_name: Option<String>,
    coalition_name: Option<String>,
    capture_time: Option<String>,
    bundle_info: Option<BundleInfo>,
    exception: Option<PayloadException>,
    termination: Option<Termination>,
    faulting_thread: Option<i64>,
    threads: Option<Vec<Thread>>,
    last_exception_backtrace: Option<Vec<Frame>>,
    used_images: Option<Vec<Image>>,
}

#[derive(Deserialize)]
struct BundleInfo {
    #[serde(rename = "CFBundleIdentifier")]
    identifier: Option<String>,
    #[serde(rename = "CFBundleShortVersionString")]
    short_version: Option<String>,
    #[serde(rename = "CFBundleVersion")]
    version: Option<String>,
}

#[derive(Deserialize)]
struct PayloadException {
    #[serde(rename = "type")]
    exception_type: Option<String>,
    signal: Option<String>,
    subtype: Option<String>,
    codes: Option<String>,
}

#[derive(Deserialize)]
struct Termination {
    indicator: Option<String>,
}

#[derive(Deserialize)]
struct Thread {
    name: Option<String>,
    queue: Option<String>,
    frames: Option<Vec<Frame>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Frame {
    image_index: Option<i64>,
    image_offset: Option<u64>,
    symbol: Option<String>,
    symbol_location: Option<i64>,
    source_file: Option<String>,
    source_line: Option<i64>,
}

#[derive(Deserialize)]
struct Image {
    name: Option<String>,
}

/// Read through a tree first, so a repeated key takes its last value instead of failing.
fn decode<T: DeserializeOwned>(data: &[u8]) -> Result<T, IosCrashReportFailure> {
    serde_json::from_slice::<Value>(data)
        .and_then(serde_json::from_value)
        // The decoder's words may quote the report; the failure says only that it is not one.
        .map_err(|_| IosCrashReportFailure::NotAReport)
}

impl IosCrashReportParser {
    /// `bug_type` of a process crash. Other types (jetsam, stackshot, analytics) are not crashes of
    /// one process and are skipped by the caller.
    pub const CRASH_BUG_TYPES: [&'static str; 1] = ["309"];
    pub const COALITION_PREFIX: &'static str = "com.apple.CoreSimulator.SimDevice.";
    pub const FILE_EXTENSION: &'static str = "ips";

    pub fn new() -> Self {
        Self
    }

    /// `path` is where the system wrote the report; it names the source and is the file the
    /// collection copies.
    pub fn parse(
        &self,
        data: &[u8],
        path: &Path,
        captured_at: SystemTime,
    ) -> Result<IosCrashReport, IosCrashReportFailure> {
        let newline = data.iter().position(|byte| *byte == b'\n').ok_or(IosCrashReportFailure::NotAReport)?;
        let header: Header = decode(&data[..newline])?;
        let payload: Payload = decode(&data[newline + 1..])?;
        let bug_type = header.bug_type.or(payload.bug_type);
        if !bug_type.as_deref().is_some_and(|bug_type| Self::CRASH_BUG_TYPES.contains(&bug_type)) {
            return Err(IosCrashReportFailure::NotACrash { bug_type });
        }
        let incident =
            header.incident_id.or(payload.incident).ok_or(IosCrashReportFailure::MissingField("incident_id"))?;
        let occurred_at = payload
            .capture_time
            .as_deref()
            .and_then(Self::date)
            .or_else(|| header.timestamp.as_deref().and_then(Self::date))
            .ok_or(IosCrashReportFailure::MissingField("captureTime"))?;

        let images = payload.used_images.unwrap_or_default();
        let mut threads = payload.threads.unwrap_or_default();
        let crashed_thread = payload.faulting_thread.and_then(|index| {
            let position = usize::try_from(index).ok().filter(|position| *position < threads.len())?;
            let thread = threads.swap_remove(position);
            Some(CrashThread::new(
                Some(index),
                thread.name,
                thread.queue,
                frames(thread.frames.unwrap_or_default(), &images),
            ))
        });
        let exception_frames = payload.last_exception_backtrace.map(|backtrace| frames(backtrace, &images));

        let termination = payload.termination.and_then(|termination| termination.indicator);
        let exception = match payload.exception {
            Some(exception) => CrashException::new(
                exception.exception_type,
                exception.signal,
                exception.subtype,
                exception.codes,
                termination,
            ),
            None => CrashException::new(None, None, None, None, termination),
        };
        let kind = if exception_frames.as_ref().is_some_and(|frames| !frames.is_empty()) {
            CrashKind::ObjcException
        } else if exception.signal.is_some() || exception.exception_type.is_some() {
            CrashKind::Signal
        } else {
            CrashKind::Unknown
        };

        let (identifier, short_version, version) = match payload.bundle_info {
            Some(info) => (info.identifier, info.short_version, info.version),
            None => (None, None, None),
        };
        let application_id = identifier.or(header.bundle_id);
        let process_name =
            payload.proc_name.or(header.name).or_else(|| application_id.clone()).unwrap_or_else(|| "?".to_owned());
        let is_system = header.is_first_party == Some(1) || application_id.is_none();

        let mut report = CrashSystemReport::new(
            incident,
            payload.pid,
            process_name,
            application_id,
            if is_system { CrashProcessRole::System } else { CrashProcessRole::Application },
            occurred_at,
            kind,
            CrashSource::new(
                CrashSourceKind::SystemReport,
                Some(path.display().to_string()),
                None,
                None,
                captured_at,
                None,
            ),
        );
        report.exception = Some(exception);
        report.crashed_thread = crashed_thread;
        report.exception_frames = exception_frames;
        report.application =
            Some(CrashApplicationInfo::new(short_version.or(header.app_version), version.or(header.build_version)));
        report.attachment = Some(CrashAttachment::File(path.to_path_buf()));
        Ok(IosCrashReport {
            simulator_udid: payload.coalition_name.as_deref().and_then(Self::simulator_udid),
            report: report.normalized(),
        })
    }

    pub fn simulator_udid(coalition: &str) -> Option<String> {
        coalition.strip_prefix(Self::COALITION_PREFIX).filter(|udid| !udid.is_empty()).map(str::to_owned)
    }

    /// `2026-11-07 13:45:38.5749 -0300`: date, time with any number of fraction digits, offset.
    pub fn date(text: &str) -> Option<SystemTime> {
        let words = |text, separator| str::split(text, separator).filter(|part: &&str| !part.is_empty());
        let [day_text, clock_text, offset] = words(text, ' ').collect::<Vec<_>>()[..] else { return None };
        let day: Vec<i64> = words(day_text, '-').filter_map(|part| part.parse().ok()).collect();
        let clock: Vec<&str> = words(clock_text, ':').collect();
        let ([year, month, day], [hour, minute, seconds]) = (day[..].try_into().ok()?, clock[..].try_into().ok()?);
        let (hour, minute): (i64, i64) = (hour.parse().ok()?, minute.parse().ok()?);
        // A report is untrusted input: check every part, never panic.
        let (second, digits) = match seconds.split_once('.') {
            Some((second, digits)) => (second, Some(digits)),
            None => (seconds, None),
        };
        let second: i64 = second.parse().ok()?;
        let in_range = (1970..=9999).contains(&year)
            && (1..=12).contains(&month)
            && (1..=31).contains(&day)
            && (0..=23).contains(&hour)
            && (0..=59).contains(&minute)
            && (0..=60).contains(&second);
        if !in_range {
            return None;
        }
        let fraction: f64 = match digits {
            // Digits only: a float parser would also take `1e5` and skew the time by hours.
            Some(digits) if !digits.is_empty() && digits.bytes().all(|byte| byte.is_ascii_digit()) => {
                format!("0.{digits}").parse().ok()?
            }
            Some(_) => return None,
            None => 0.0,
        };
        let offset = offset.as_bytes();
        if offset.len() != 5 || !matches!(offset[0], b'+' | b'-') {
            return None;
        }
        let number = |bytes: &[u8]| std::str::from_utf8(bytes).ok()?.parse::<i64>().ok();
        let offset_magnitude = number(&offset[1..3])? * 3_600 + number(&offset[3..5])? * 60;
        let offset_seconds = if offset[0] == b'-' { -offset_magnitude } else { offset_magnitude };
        // The largest offset a time zone may have.
        if offset_seconds.abs() > 18 * 3_600 {
            return None;
        }

        // A day past the end of its month runs into the next one.
        let date = NaiveDate::from_ymd_opt(i32::try_from(year).ok()?, u32::try_from(month).ok()?, 1)?
            .checked_add_days(Days::new(u64::try_from(day - 1).ok()?))?;
        let midnight = date.and_hms_opt(0, 0, 0)?.and_utc().timestamp();
        let whole = midnight + hour * 3_600 + minute * 60 + second - offset_seconds;
        let since_epoch = Duration::from_secs(whole.unsigned_abs());
        let whole = if whole < 0 { UNIX_EPOCH.checked_sub(since_epoch) } else { UNIX_EPOCH.checked_add(since_epoch) };
        whole?.checked_add(Duration::from_secs_f64(fraction))
    }
}

fn frames(frames: Vec<Frame>, images: &[Image]) -> Vec<CrashFrame> {
    (0_i64..)
        .zip(frames)
        .map(|(index, frame)| {
            let image = frame
                .image_index
                .and_then(|image| usize::try_from(image).ok())
                .and_then(|image| images.get(image))
                .and_then(|image| image.name.clone());
            CrashFrame {
                index,
                image,
                symbol: frame.symbol,
                symbol_offset: frame.symbol_location,
                image_offset: frame.image_offset,
                file: frame.source_file,
                line: frame.source_line,
                raw: None,
            }
            .normalized()
        })
        .collect()
}
