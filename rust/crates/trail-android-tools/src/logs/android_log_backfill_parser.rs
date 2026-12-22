//! Android's `logcat` text as structured entries.

use std::collections::VecDeque;

use trail_android::{AndroidLogLineFramer, FramedLine};
use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_diagnostics::{LogBackfillLimits, LogBackfillProviderPayload, LogBackfillRequest, LogEntry, LogSeverity};

use crate::text::trim_blanks;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AndroidLogFollowLine {
    Entry(Box<LogEntry>),
    Ignored,
    Malformed,
    Oversized,
}

struct Threadtime<'a> {
    timestamp: String,
    process_id: i64,
    thread_id: i64,
    level: &'a str,
    tag: &'a str,
    message: &'a str,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidLogBackfillParser;

impl AndroidLogBackfillParser {
    pub fn parse(&self, output: &str, request: &LogBackfillRequest) -> LogBackfillProviderPayload {
        self.parse_bounded(output, request, LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES)
    }

    pub fn parse_bounded(
        &self,
        output: &str,
        request: &LogBackfillRequest,
        maximum_raw_line_bytes: usize,
    ) -> LogBackfillProviderPayload {
        // The newest `limit` entries.
        let capacity = usize::try_from(request.limit).unwrap_or(1).max(1);
        let mut accepted: VecDeque<LogEntry> = VecDeque::new();
        let (mut malformed, mut oversized, mut result_limited) = (0_i64, 0_i64, 0_i64);

        let mut framer = AndroidLogLineFramer::new(maximum_raw_line_bytes);
        let mut framed = framer.consume(output.as_bytes());
        framed.extend(framer.finish());
        for event in framed {
            let line = match event {
                FramedLine::Line(raw) => self.parse_follow_line(&raw, maximum_raw_line_bytes),
                FramedLine::Oversized => AndroidLogFollowLine::Oversized,
            };
            match line {
                AndroidLogFollowLine::Entry(entry) => {
                    if accepted.len() == capacity {
                        accepted.pop_front();
                        result_limited = result_limited.saturating_add(1);
                    }
                    accepted.push_back(*entry);
                }
                AndroidLogFollowLine::Ignored => {}
                AndroidLogFollowLine::Malformed => malformed = malformed.saturating_add(1),
                AndroidLogFollowLine::Oversized => oversized = oversized.saturating_add(1),
            }
        }

        let dropped = malformed.saturating_add(oversized).saturating_add(result_limited);
        LogBackfillProviderPayload {
            entries: accepted.into(),
            truncated: dropped > 0,
            dropped_line_count: dropped,
            diagnostics: Self::diagnostics(malformed, oversized, result_limited),
            coverage_start: None,
        }
    }

    pub fn parse_follow_line(&self, raw: &str, maximum_raw_line_bytes: usize) -> AndroidLogFollowLine {
        let line = raw.strip_suffix('\r').unwrap_or(raw);
        if line.trim().is_empty() {
            return AndroidLogFollowLine::Ignored;
        }
        if line.len() > maximum_raw_line_bytes {
            return AndroidLogFollowLine::Oversized;
        }
        if line.starts_with("--------- beginning of ") {
            return AndroidLogFollowLine::Ignored;
        }
        let tag_of = |tag: &str| (!tag.is_empty()).then(|| tag.to_owned());
        let entry = |entry: LogEntry| AndroidLogFollowLine::Entry(Box::new(entry));

        if let Some(parsed) = Self::parse_threadtime(line) {
            if !Self::fits_public_limits(&parsed) {
                return AndroidLogFollowLine::Oversized;
            }
            let mut log = LogEntry::new(line, Self::severity_of_level(parsed.level), parsed.message);
            log.source_timestamp = Some(parsed.timestamp);
            log.source_level = Some(parsed.level.to_owned());
            log.tag = tag_of(parsed.tag);
            log.process_id = Some(parsed.process_id);
            log.thread_id = Some(parsed.thread_id);
            return entry(log);
        }
        if let Some((level, tag, message)) = Self::parse_brief(line) {
            if message.len() > LogBackfillLimits::MAXIMUM_MESSAGE_BYTES
                || tag.len() > LogBackfillLimits::MAXIMUM_TAG_BYTES
            {
                return AndroidLogFollowLine::Oversized;
            }
            let mut log = LogEntry::new(line, Self::severity_of_level(level), message);
            log.source_level = Some(level.to_owned());
            log.tag = tag_of(tag);
            return entry(log);
        }

        // Android stack traces and native continuation lines do not repeat the threadtime prefix.
        // They are kept as entries: dropping them would erase the most useful part of an exception.
        if line.len() > LogBackfillLimits::MAXIMUM_MESSAGE_BYTES {
            return AndroidLogFollowLine::Oversized;
        }
        entry(LogEntry::new(line, Self::severity_of_message(line), line))
    }

    /// Android's stable `logcat -v threadtime` representation. The tag may contain spaces, while
    /// the message may contain any text including colons.
    fn parse_threadtime(line: &str) -> Option<Threadtime<'_>> {
        let mut rest = line;
        let mut take = || {
            let trimmed = rest.trim_start_matches(' ');
            let end = trimmed.find(' ').unwrap_or(trimmed.len());
            let (token, after) = trimmed.split_at(end);
            rest = after;
            (!token.is_empty()).then_some(token)
        };
        let date = take().filter(|value| Self::is_logcat_date(value))?;
        let time = take().filter(|value| Self::is_logcat_time(value))?;
        let number = |token: &str| token.parse::<i64>().ok().filter(|value| *value >= 0);
        let process_id = number(take()?)?;
        let thread_id = number(take()?)?;
        let level = take().filter(|level| level.len() == 1)?;
        let (tag, message) = rest.trim_start_matches(' ').split_once(':')?;
        Some(Threadtime {
            timestamp: format!("{date} {time}"),
            process_id,
            thread_id,
            level,
            tag: trim_blanks(tag),
            message: message.strip_prefix(' ').unwrap_or(message),
        })
    }

    fn is_shaped(value: &str, separators: &[(usize, u8)]) -> bool {
        value.bytes().enumerate().all(|(index, byte)| {
            match separators.iter().find(|(position, _)| *position == index) {
                Some((_, separator)) => byte == *separator,
                None => byte.is_ascii_digit(),
            }
        })
    }

    fn is_logcat_date(value: &str) -> bool {
        match value.len() {
            5 => Self::is_shaped(value, &[(2, b'-')]),
            10 => Self::is_shaped(value, &[(4, b'-'), (7, b'-')]),
            _ => false,
        }
    }

    fn is_logcat_time(value: &str) -> bool {
        value.len() == 12 && Self::is_shaped(value, &[(2, b':'), (5, b':'), (8, b'.')])
    }

    /// `L/Tag(  123): message`.
    fn parse_brief(line: &str) -> Option<(&str, &str, &str)> {
        let bytes = line.as_bytes();
        if bytes.len() < 4 || bytes[1] != b'/' {
            return None;
        }
        let level = line.get(..1)?;
        let open = 2 + bytes[2..].iter().position(|byte| *byte == b'(')?;
        let close = open + bytes[open..].iter().position(|byte| *byte == b')')?;
        if bytes.get(close + 1) != Some(&b':') {
            return None;
        }
        trim_blanks(&line[open + 1..close]).parse::<i64>().ok().filter(|process| *process >= 0)?;
        let message = &line[close + 2..];
        Some((level, trim_blanks(&line[2..open]), message.strip_prefix(' ').unwrap_or(message)))
    }

    fn severity_of_level(level: &str) -> LogSeverity {
        match level.to_uppercase().as_str() {
            "A" | "F" => LogSeverity::Critical,
            "E" => LogSeverity::Error,
            "W" => LogSeverity::Warning,
            "I" => LogSeverity::Info,
            "D" => LogSeverity::Debug,
            "V" => LogSeverity::Trace,
            _ => LogSeverity::Unknown,
        }
    }

    fn severity_of_message(message: &str) -> LogSeverity {
        let lower = message.to_lowercase();
        let words: Vec<&str> = lower.split(|c: char| !c.is_alphabetic()).filter(|word| !word.is_empty()).collect();
        let has = |any: &[&str]| words.iter().any(|word| any.contains(word));
        if has(&["error", "fault", "fatal", "exception"]) {
            LogSeverity::Error
        } else if has(&["warn", "warning"]) {
            LogSeverity::Warning
        } else if has(&["debug"]) {
            LogSeverity::Debug
        } else {
            LogSeverity::Info
        }
    }

    fn fits_public_limits(parsed: &Threadtime<'_>) -> bool {
        parsed.timestamp.len() <= LogBackfillLimits::MAXIMUM_SOURCE_TIMESTAMP_BYTES
            && parsed.level.len() <= LogBackfillLimits::MAXIMUM_SOURCE_LEVEL_BYTES
            && parsed.message.len() <= LogBackfillLimits::MAXIMUM_MESSAGE_BYTES
            && parsed.tag.len() <= LogBackfillLimits::MAXIMUM_TAG_BYTES
    }

    fn diagnostics(malformed: i64, oversized: i64, result_limited: i64) -> Vec<SafeDiagnostic> {
        [
            (malformed, "android_log_lines_malformed", "Some Android logcat lines did not use the threadtime format."),
            (oversized, "android_log_lines_oversized", "Some Android logcat lines exceeded the supported size limit."),
            (
                result_limited,
                "android_log_result_limited",
                "Some older Android logcat lines were omitted to honor the requested limit.",
            ),
        ]
        .into_iter()
        .filter(|(count, _, _)| *count > 0)
        .map(|(count, code, message)| {
            SafeDiagnostic::new(code, message, vec![DiagnosticField::new("count", count.to_string())])
        })
        .collect()
    }
}
