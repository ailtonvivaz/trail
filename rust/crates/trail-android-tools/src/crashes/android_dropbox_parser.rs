//! Reads `dumpsys dropbox --print <tags…>`: the system's stored crash reports, readable as shell
//! without root (measured on the Android 16 Emulator).
//!
//! Each entry: a `====` separator, `YYYY-MM-DD HH:MM:SS[.mmm] <tag> (text, N bytes)`, `Key: value`
//! headers (none for a tombstone), a blank line and the body as the system wrote it.

use std::collections::HashMap;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use chrono::{DateTime, Datelike, NaiveDate, TimeDelta, TimeZone, Utc};
use trail_diagnostics::{
    CrashApplicationInfo, CrashAttachment, CrashException, CrashFrame, CrashKind, CrashProcessRole, CrashSource,
    CrashSourceKind, CrashSystemReport, CrashThread,
};
use trail_logging::{Area, LogValue, Logger};

use super::android_crash_log_reader::AndroidNativeCrashText;
use super::android_crash_text::AndroidCrashText;
use crate::text::{split_runs, trim_blanks};

pub(crate) static LOG: Logger = Logger::new(Area::Android, "crashes");

/// Years a real entry can carry; anything else is not a header (and would overflow ids).
const PLAUSIBLE_YEARS: std::ops::RangeInclusive<i32> = 1970..=9999;

#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidDropboxParser;

/// One entry as split from the dump.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DropboxEntry {
    pub lines: Vec<String>,
    /// Whether its start is proven: it is the first entry, or the entry before it had a printed
    /// byte count and every one of those bytes was consumed before this separator. An entry split
    /// off by a header alone may be text the previous entry's body carried, so it is recorded raw
    /// and attributed to nothing.
    pub is_attributable: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DropboxRawLine {
    /// The line decoded as UTF-8; invalid bytes become U+FFFD only here, never in the count.
    pub text: String,
    /// The line's raw length in bytes, without its newline.
    pub byte_count: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DropboxHeader {
    pub date: SystemTime,
    pub tag: String,
    pub is_text: bool,
    /// The printed length of a plain text entry; `None` for compressed or unreadable counts.
    pub byte_count: Option<i64>,
}

impl AndroidDropboxParser {
    pub const SEPARATOR: &'static str = "========================================";

    /// Crash tags Trail reads, with the kind each one is, in name order.
    pub const TAGS: [(&'static str, CrashKind); 8] = [
        ("SYSTEM_TOMBSTONE", CrashKind::NativeSignal),
        ("data_app_anr", CrashKind::Anr),
        ("data_app_crash", CrashKind::JavaException),
        ("data_app_native_crash", CrashKind::NativeSignal),
        ("system_app_anr", CrashKind::Anr),
        ("system_app_crash", CrashKind::JavaException),
        ("system_app_native_crash", CrashKind::NativeSignal),
        ("system_server_crash", CrashKind::JavaException),
    ];

    pub fn kind_of(tag: &str) -> Option<CrashKind> {
        Self::TAGS.iter().find(|(name, _)| *name == tag).map(|(_, kind)| *kind)
    }

    /// One shell line that prints, per crash entry, `TAG <tag>` and then that entry's own dump as
    /// one unwrapped base64 line: every entry of the crash tags, or one day's (`YYYY-MM-DD`,
    /// device-local).
    ///
    /// Each entry is printed alone because a dump's first entry is the only one whose start is
    /// proven when the entries are compressed (ANRs are): their byte count is the compressed size,
    /// so a later entry in a shared dump can only be kept unattributed. The listing (`dumpsys
    /// dropbox <tag> [day]`, no `--print`) gives each entry's `YYYY-MM-DD HH:MM:SS`, and dropbox
    /// ANDs its search arguments (each must equal the tag or be part of the entry's date), so
    /// `--print <tag> "<date> <time>"` prints that entry. A forged listing line can only name a
    /// time: what prints for it is still dropbox's own entry, or nothing.
    /// A body can never forge the framing (base64 has no newline), and a dump cut at the output
    /// limit loses only its last entries.
    pub fn dump_script(day: Option<&str>) -> String {
        let day_argument = day.map(|day| format!(" {day}")).unwrap_or_default();
        let tags = Self::TAGS.map(|(tag, _)| tag).join(" ");
        let stamp = "^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} $t ";
        format!(
            "for t in {tags}; do dumpsys dropbox $t{day_argument} | grep -E \"{stamp}\" | cut -d\" \" -f1,2 | uniq\
             \x20| while read d h; do echo \"TAG $t\"; dumpsys dropbox --print $t \"$d $h\" | base64 -w 0; echo; \
             done; done"
        )
    }

    /// `dump_script`'s output → each tag's raw dump. A line that does not decode (cut at the limit)
    /// is skipped with a debug log.
    pub fn tag_dumps(output: &str) -> Vec<(String, Vec<u8>)> {
        let mut result = Vec::new();
        let mut pending_tag: Option<&str> = None;
        for raw in output.split('\n') {
            let line = raw.trim();
            if let Some(tag) = line.strip_prefix("TAG ") {
                pending_tag = Self::kind_of(tag).map(|_| tag);
                continue;
            }
            let Some(tag) = pending_tag.take() else { continue };
            if line.is_empty() {
                continue;
            }
            match base64::engine::general_purpose::STANDARD.decode(line) {
                Ok(dump) => result.push((tag.to_owned(), dump)),
                Err(_) => {
                    LOG.debug("Dropbox dump did not decode (cut at the limit?)", &[("tag", LogValue::private(tag))])
                }
            }
        }
        result
    }

    /// `date`'s day as dropbox prints it in `time_zone` (the device's).
    pub fn day(date: SystemTime, time_zone: impl TimeZone) -> String {
        let local = DateTime::<Utc>::from(date).with_timezone(&time_zone);
        format!("{:04}-{:02}-{:02}", local.year(), local.month(), local.day())
    }

    /// `time_zone` is the device's: entry times are printed in its local time without an offset.
    /// `output` is the dump's raw bytes, so byte counts are checked against what the device sent.
    /// `tag`: the dump holds only this tag's entries, so a header of any other tag is body text.
    pub fn parse(
        &self,
        output: &[u8],
        tag: Option<&str>,
        time_zone: impl TimeZone,
        captured_at: SystemTime,
    ) -> Vec<CrashSystemReport> {
        Self::entries(output, tag)
            .iter()
            .filter_map(|entry| Self::parse_entry(entry, time_zone.clone(), captured_at))
            .collect()
    }

    /// Splits the dump into entries. A body is untrusted text and may itself contain the separator
    /// and a header:
    /// - in a plain text entry (`(text, N bytes)`), lines belong to the body until its N raw bytes
    ///   are consumed, and only then can a separator start the next entry (proven when that entry
    ///   was proven; an unproven entry's count proves nothing);
    /// - in an entry without a usable count (compressed), a separator starts the next entry only
    ///   when a well-formed header of a crash tag follows, timed no earlier than the current one;
    ///   that next entry is unproven (`is_attributable` false).
    pub fn entries(output: &[u8], only_tag: Option<&str>) -> Vec<DropboxEntry> {
        let lines = Self::raw_lines(output);
        // UTC only to recognize a header while splitting; dates are read again with the device's
        // zone.
        let header = |line: &str| Self::header(line, Utc);
        let mut entries = Vec::new();
        let mut current: Option<DropboxEntry> = None;
        let mut current_header: Option<DropboxHeader> = None;
        // Raw body bytes of the current entry still to come; `None` when the count is unknown.
        let mut remaining: Option<i64> = None;
        let mut expecting_header = false;
        for (index, line) in lines.iter().enumerate() {
            if line.text == Self::SEPARATOR
                && let Some(next) = lines.get(index + 1).and_then(|line| header(&line.text))
                && only_tag.is_none_or(|tag| next.tag == tag)
            {
                let boundary = match (&current, remaining) {
                    (None, _) => Some(true),
                    // A count only proves the next start if the entry that printed it was proven
                    // itself: an unproven entry's header may be forged along with its count.
                    (Some(entry), Some(left)) => (left <= 0).then_some(entry.is_attributable),
                    (Some(_), None) => {
                        let later = current_header.as_ref().is_none_or(|header| next.date >= header.date);
                        (Self::kind_of(&next.tag).is_some() && later).then_some(false)
                    }
                };
                if let Some(is_attributable) = boundary {
                    entries.extend(current.take());
                    current = Some(DropboxEntry { lines: Vec::new(), is_attributable });
                    current_header = None;
                    remaining = None;
                    expecting_header = true;
                    continue;
                }
            }
            let Some(entry) = current.as_mut() else { continue };
            entry.lines.push(line.text.clone());
            if expecting_header {
                expecting_header = false;
                current_header = header(&line.text);
                remaining = current_header.as_ref().and_then(|header| header.byte_count);
            } else if let Some(left) = remaining {
                remaining = Some(left.saturating_sub(line.byte_count as i64 + 1));
            }
        }
        entries.extend(current);
        entries
    }

    /// Lines of the raw dump, split on `\n`; a trailing `\r` is dropped from the text (and kept in
    /// the count, since it was sent).
    pub fn raw_lines(data: &[u8]) -> Vec<DropboxRawLine> {
        data.split(|byte| *byte == b'\n')
            .map(|bytes| {
                let mut text = String::from_utf8_lossy(bytes).into_owned();
                if text.ends_with('\r') {
                    text.pop();
                }
                DropboxRawLine { text, byte_count: bytes.len() }
            })
            .collect()
    }

    fn parse_entry(
        entry: &DropboxEntry,
        time_zone: impl TimeZone,
        captured_at: SystemTime,
    ) -> Option<CrashSystemReport> {
        let lines = &entry.lines;
        let header_index = lines.iter().position(|line| !line.is_empty())?;
        let header = Self::header(&lines[header_index], time_zone)?;
        let tag_kind = Self::kind_of(&header.tag)?;
        if !header.is_text {
            LOG.debug("Dropbox entry skipped: not text", &[("tag", LogValue::private(&header.tag))]);
            return None;
        }

        let mut fields: HashMap<&str, &str> = HashMap::new();
        let mut body_start = header_index + 1;
        while let Some(line) = lines.get(body_start) {
            if line.is_empty() {
                body_start += 1;
                break;
            }
            let Some((key, value)) = line.split_once(": ").filter(|_| !line.starts_with("*** ")) else { break };
            fields.insert(key, value);
            body_start += 1;
        }
        let body: Vec<&str> = lines[body_start.min(lines.len())..].iter().map(String::as_str).collect();
        let text = lines[header_index..].join("\n");
        let milliseconds = Self::epoch_milliseconds(header.date)?;
        let id = Self::system_report_id(&header.tag, milliseconds, &text);
        let source = |kind: CrashSourceKind| {
            CrashSource::new(kind, Some(id.clone()), None, Some(text.clone()), captured_at, Some(id.clone()))
        };

        if !entry.is_attributable {
            // Its start is not proven: it may be text the previous entry carried. Kept raw, read
            // for nothing — no app, no pid, no kind — so it never joins or names a crash.
            LOG.debug("Dropbox entry kept unattributed", &[("tag", LogValue::private(&header.tag))]);
            // Never stands for a user app: kept with the system role, out of the app's list, its
            // actions and its pill (it may be text another entry carried).
            let mut report = CrashSystemReport::new(
                id.clone(),
                None,
                header.tag.clone(),
                None,
                CrashProcessRole::System,
                header.date,
                CrashKind::Unknown,
                source(CrashSourceKind::Dropbox),
            );
            report.attachment = Some(CrashAttachment::Contents {
                name: format!("dropbox-{}-{milliseconds}-unattributed.txt", header.tag),
                data: text.clone().into_bytes(),
            });
            return Some(report);
        }

        let package_info = fields.get("Package").map(|value| Self::package_field(value));
        let mut application_id = package_info
            .as_ref()
            .map(|info| info.id.clone())
            .or_else(|| AndroidCrashText::package(fields.get("Process").copied()));
        let mut pid: Option<i32> = fields.get("PID").and_then(|value| trim_blanks(value).parse().ok());
        let mut kind = tag_kind;
        let message;
        let mut exception = None;
        let thread;
        let mut native_process = None;
        let thread_of =
            |frames: Vec<CrashFrame>| (!frames.is_empty()).then(|| CrashThread::new(None, None, None, frames));

        match tag_kind {
            CrashKind::NativeSignal => {
                let native = AndroidNativeCrashText::new(&body);
                pid = pid.or(native.pid);
                application_id = application_id.or_else(|| AndroidCrashText::package(native.process.as_deref()));
                native_process = native.process;
                message = native.abort_message;
                exception = Some(native.exception);
                thread = thread_of(native.frames);
            }
            CrashKind::Anr => {
                message =
                    fields.get("Subject").map(|subject| (*subject).to_owned()).or_else(|| Self::anr_subject(&body));
                thread = Self::anr_main_thread(&body);
            }
            _ => {
                let (exception_line, frames) = Self::java_body(&body);
                let exception_type = exception_line.and_then(AndroidCrashText::exception_type);
                message = exception_line.map(str::to_owned);
                if AndroidCrashText::is_javascript_fatal(exception_type.as_deref()) {
                    kind = CrashKind::JsFatal;
                }
                exception = Some(CrashException::new(exception_type, None, None, None, None));
                thread = thread_of(frames);
            }
        }

        let process_name = fields
            .get("Process")
            .map(|name| (*name).to_owned())
            .or(native_process)
            .or_else(|| application_id.clone())
            .unwrap_or_else(|| header.tag.clone());
        let is_tombstone = header.tag == "SYSTEM_TOMBSTONE";
        // A tombstone names its process; a system daemon is a path (`/system/bin/…`).
        let is_system = header.tag.starts_with("system_")
            || (is_tombstone && application_id.as_deref().unwrap_or("/").starts_with('/'));
        let role = if is_system { CrashProcessRole::System } else { CrashProcessRole::Application };
        let source_kind = if is_tombstone { CrashSourceKind::Tombstone } else { CrashSourceKind::Dropbox };
        let mut report = CrashSystemReport::new(
            id.clone(),
            pid,
            process_name,
            application_id.filter(|_| !(is_system && is_tombstone)),
            role,
            header.date,
            kind,
            source(source_kind),
        );
        report.exception = exception;
        report.message = message.filter(|message| !message.is_empty());
        report.crashed_thread = thread;
        report.application = package_info.map(|info| CrashApplicationInfo::new(info.version, info.build));
        report.attachment = Some(CrashAttachment::Contents {
            name: format!("dropbox-{}-{milliseconds}.txt", header.tag),
            data: text.clone().into_bytes(),
        });
        Some(report)
    }

    /// `2026-11-07 14:00:31 data_app_crash (text, 1210 bytes)`; the time may carry milliseconds.
    pub fn header(line: &str, time_zone: impl TimeZone) -> Option<DropboxHeader> {
        let tokens = split_runs(line, ' ', 3);
        if tokens.len() < 3 {
            return None;
        }
        let day: Vec<i32> = tokens[0].split('-').filter_map(|part| part.parse().ok()).collect();
        let clock: Vec<&str> = tokens[1].split(':').filter(|part| !part.is_empty()).collect();
        let ([year, month, day_of_month], [hour, minute, seconds]) =
            (day[..].try_into().ok()?, clock[..].try_into().ok()?);
        // Device output is untrusted: every number is checked.
        let (second, fraction) = match seconds.split_once('.') {
            Some((second, digits)) => {
                // Digits only: a float parser would also take `1e5` and skew the time by hours.
                if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
                    return None;
                }
                (second, format!("0.{digits}").parse::<f64>().ok()?)
            }
            None => (seconds, 0.0),
        };
        let (hour, minute, second): (i64, i64, i64) = (hour.parse().ok()?, minute.parse().ok()?, second.parse().ok()?);
        let in_range = PLAUSIBLE_YEARS.contains(&year)
            && (1..=12).contains(&month)
            && (1..=31).contains(&day_of_month)
            && (0..=23).contains(&hour)
            && (0..=59).contains(&minute)
            && (0..=60).contains(&second);
        if !in_range {
            return None;
        }
        // A day past the month's end and a leap second roll over into what follows.
        let local = NaiveDate::from_ymd_opt(year, month as u32, 1)?.and_hms_opt(0, 0, 0)?
            + TimeDelta::days(i64::from(day_of_month) - 1)
            + TimeDelta::seconds(hour * 3_600 + minute * 60 + second);
        // A time the zone repeats is its first one; a time it skips moves past the gap.
        let whole = time_zone
            .from_local_datetime(&local)
            .earliest()
            .or_else(|| time_zone.from_local_datetime(&(local + TimeDelta::hours(1))).earliest())?;
        let rest = tokens.get(3).copied().unwrap_or("");
        Some(DropboxHeader {
            date: SystemTime::from(whole) + Duration::from_secs_f64(fraction),
            tag: tokens[2].to_owned(),
            is_text: rest.starts_with("(text") || rest.starts_with("(compressed text"),
            byte_count: if rest.starts_with("(text, ") { Self::byte_count(rest) } else { None },
        })
    }

    /// `(text, 1210 bytes)` → 1210. Only a plain text entry's count is its printed length; a
    /// compressed entry's is not.
    pub fn byte_count(text: &str) -> Option<i64> {
        let value: i64 = text.strip_prefix("(text, ")?.strip_suffix(" bytes)")?.parse().ok()?;
        (value >= 0).then_some(value)
    }

    /// `<tag>@<epoch-ms>#<hash>`: the same entry gets the same id in every dump (full or by day,
    /// proven or not), so dedup never makes it twice. FNV-1a 64 of the entry's text after the date
    /// and time it opens with: those are printed in the zone the device has when it is asked.
    pub fn system_report_id(tag: &str, milliseconds: i64, text: &str) -> String {
        let hash =
            text.splitn(3, ' ').nth(2).unwrap_or(text).bytes().fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| {
                (hash ^ u64::from(byte)).wrapping_mul(0x0000_0100_0000_01b3)
            });
        format!("{tag}@{milliseconds}#{hash:x}")
    }

    /// Milliseconds since 1970, or `None` when the date cannot be one.
    pub fn epoch_milliseconds(date: SystemTime) -> Option<i64> {
        let nanoseconds = match date.duration_since(UNIX_EPOCH) {
            Ok(after) => i128::try_from(after.as_nanos()).ok()?,
            Err(before) => -i128::try_from(before.duration().as_nanos()).ok()?,
        };
        let half = if nanoseconds < 0 { -500_000 } else { 500_000 };
        i64::try_from((nanoseconds + half) / 1_000_000).ok()
    }

    /// `com.x v12 (1.2.0)` → id, build `12`, version `1.2.0`.
    pub fn package_field(value: &str) -> DropboxPackage {
        let tokens = split_runs(value, ' ', 2);
        DropboxPackage {
            id: tokens.first().copied().unwrap_or(value).to_owned(),
            build: tokens.get(1).and_then(|token| token.strip_prefix('v')).map(str::to_owned),
            version: tokens.get(2).and_then(|token| token.strip_prefix('(')?.strip_suffix(')')).map(str::to_owned),
        }
    }

    /// The exception line and its own frames; a `Caused by:` chain stays in the raw text.
    pub fn java_body<'a>(body: &[&'a str]) -> (Option<&'a str>, Vec<CrashFrame>) {
        let mut exception_line = None;
        let mut frames = Vec::new();
        for line in body {
            if line.starts_with("Caused by:") {
                break;
            }
            if let Some(frame) = AndroidCrashText::java_frame(line, frames.len() as i64) {
                frames.push(frame);
            } else if exception_line.is_none() && !trim_blanks(line).is_empty() {
                exception_line = Some(*line);
            }
        }
        (exception_line, frames)
    }

    /// An ANR's `Subject:` when the system printed it in the body, after the pressure and CPU
    /// blocks (Android 16 does): searched only before the first thread dump (`----- pid N at …`),
    /// so a stack's text never stands for it.
    pub fn anr_subject(body: &[&str]) -> Option<String> {
        body.iter()
            .take_while(|line| !line.starts_with("----- pid "))
            .find_map(|line| AndroidCrashText::value("Subject", line).filter(|subject| !subject.is_empty()))
            .map(str::to_owned)
    }

    /// An ANR's `"main"` thread stack, as the trace printed it.
    pub fn anr_main_thread(body: &[&str]) -> Option<CrashThread> {
        let start = body.iter().position(|line| line.starts_with("\"main\""))?;
        let mut frames: Vec<CrashFrame> = Vec::new();
        for line in &body[start + 1..] {
            if trim_blanks(line).is_empty() {
                break;
            }
            frames.extend(AndroidCrashText::java_frame(line, frames.len() as i64));
        }
        (!frames.is_empty()).then(|| CrashThread::new(None, Some("main".to_owned()), None, frames))
    }
}

/// What the `Package:` header of an entry says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DropboxPackage {
    pub id: String,
    pub build: Option<String>,
    pub version: Option<String>,
}
