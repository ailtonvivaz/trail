//! Line-based parser for the output of `xcodebuild -downloadPlatform iOS`, and how that run failed.
//!
//! Format measured with Xcode 27.2 and iOS 27.3 beta 2 `24C5049d`. The tool redraws one line with
//! carriage returns, so split on `\r` and `\n`. Numbers follow the Mac's locale (`70,6%` on a pt-BR
//! Mac, `70.6%` on en):
//!
//! ```text
//! Finding content...
//! Downloading iOS 27.3 Simulator (24C5049d) (arm64): Preparing to download...
//! Downloading iOS 27.3 Simulator (24C5049d) (arm64): 70,6% (6,35 GB of 8,99 GB)
//! Downloading iOS 27.3 Simulator (24C5049d) (arm64): Installing...
//! Downloading iOS 27.3 Simulator (24C5049d) (arm64): Done.
//! iOS 27.3 (24C5049d) - 03AD849E-1418-4E11-A481-6B30D5E90CF5
//! ```
//!
//! "Duplicate of" (already installed) is from public reports and unmeasured.

use std::sync::LazyLock;

use regex::Regex;
use trail_device::{PlatformSetupFailureClass, PlatformSetupPhase, PlatformSetupProgress};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

/// What one line means for setup.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum XcodeDownloadLineEvent {
    Progress(PlatformSetupProgress),
    /// "Duplicate of …": the runtime is already installed. The caller treats it as success.
    AlreadyInstalled,
    /// The download finished; installing follows.
    Finished,
}

/// The only place the line formats are written down.
mod patterns {
    /// `Downloading iOS 27.3 Simulator (24C5049d) (arm64): <status>`
    pub const STATUS_PREFIX: &str = r"(?i)^downloading\b.*?:\s*(.*)$";
    pub const DUPLICATE: &str = "duplicate of";
    pub const FINDING: &str = "finding content";
    pub const PREPARING: &str = "preparing";
    pub const INSTALLING: &str = "installing";
    pub const DONE: &str = "done";
    /// The last line: `iOS 27.3 (24C5049d) - <runtime image UUID>`.
    pub const INSTALLED: &str = r"^\S.*\([0-9A-Za-z]+\)\s+-\s+[0-9A-Fa-f-]{36}$";
    /// `70,6%` or `70.6%`
    pub const PERCENT: &str = r"(\d+(?:[.,]\d+)?)\s*%";
    /// `(6,35 GB of 8,99 GB)`
    pub const BYTES: &str = r"(?i)(\d+(?:[.,]\d+)?)\s*([KMGT]?B)\s+of\s+(\d+(?:[.,]\d+)?)\s*([KMGT]?B)";
    pub const SERVER_CODE: &str = r"code[=: ]+(41|49)\b";
    pub const SERVER_STATUS: &str = r"\b(?:http|status)[ :=]*5\d\d\b";
    pub const SERVER_PHRASE: &str =
        r"\b5\d\d (?:internal server error|bad gateway|service unavailable|gateway time-?out)";
}

fn compiled(pattern: &str) -> Option<Regex> {
    Regex::new(pattern)
        .inspect_err(|error| {
            LOG.debug("Xcode download pattern failed to compile", &[("error", LogValue::error(error))]);
        })
        .ok()
}

macro_rules! pattern {
    ($name:ident, $source:ident) => {
        static $name: LazyLock<Option<Regex>> = LazyLock::new(|| compiled(patterns::$source));
    };
}

pattern!(STATUS_PREFIX, STATUS_PREFIX);
pattern!(INSTALLED, INSTALLED);
pattern!(PERCENT, PERCENT);
pattern!(BYTES, BYTES);
pattern!(SERVER_CODE, SERVER_CODE);
pattern!(SERVER_STATUS, SERVER_STATUS);
pattern!(SERVER_PHRASE, SERVER_PHRASE);

fn matches(pattern: &Option<Regex>, text: &str) -> bool {
    pattern.as_ref().is_some_and(|pattern| pattern.is_match(text))
}

fn captures<'a>(pattern: &Option<Regex>, text: &'a str) -> Option<Vec<&'a str>> {
    let found = pattern.as_ref()?.captures(text)?;
    found.iter().skip(1).map(|group| group.map(|group| group.as_str())).collect()
}

/// Unknown lines yield `None`; nothing here can fail.
#[derive(Debug, Clone, Copy, Default)]
pub struct XcodeDownloadOutputParser {
    /// Total from the plan (index `fileSize`), used to turn a bare percentage into bytes when the line
    /// carries no byte counts.
    pub expected_total_bytes: Option<i64>,
}

fn progress(phase: PlatformSetupPhase) -> Option<XcodeDownloadLineEvent> {
    Some(XcodeDownloadLineEvent::Progress(PlatformSetupProgress::new(phase)))
}

fn downloading(done: i64, total: i64) -> Option<XcodeDownloadLineEvent> {
    let mut update = PlatformSetupProgress::new(PlatformSetupPhase::Downloading);
    update.bytes_done = Some(done);
    update.bytes_total = Some(total);
    Some(XcodeDownloadLineEvent::Progress(update))
}

impl XcodeDownloadOutputParser {
    pub fn parse(&self, line: &str) -> Option<XcodeDownloadLineEvent> {
        let text = line.trim();
        if text.is_empty() {
            return None;
        }
        let lowered = text.to_lowercase();
        if lowered.contains(patterns::DUPLICATE) {
            return Some(XcodeDownloadLineEvent::AlreadyInstalled);
        }
        if lowered.starts_with(patterns::FINDING) {
            return progress(PlatformSetupPhase::Preparing);
        }
        if matches(&INSTALLED, text) {
            return Some(XcodeDownloadLineEvent::Finished);
        }
        let body = captures(&STATUS_PREFIX, text)?.first()?.trim();
        let lowered_body = body.to_lowercase();
        if body.is_empty() || lowered_body.starts_with(patterns::PREPARING) {
            return progress(PlatformSetupPhase::Preparing);
        }
        if lowered_body.starts_with(patterns::INSTALLING) {
            return progress(PlatformSetupPhase::Installing);
        }
        if lowered_body.starts_with(patterns::DONE) {
            return Some(XcodeDownloadLineEvent::Finished);
        }
        if let Some((done, total)) = parse_bytes(body) {
            return downloading(done, total);
        }
        let percent = captures(&PERCENT, body).and_then(|groups| number(groups.first()?))?;
        let total = self.expected_total_bytes.filter(|total| *total > 0)?;
        let fraction = (percent / 100.0).clamp(0.0, 1.0);
        downloading((total as f64 * fraction).round() as i64, total)
    }
}

/// `6,35` or `6.35` (the tool follows the Mac's locale; sizes never carry a group separator).
fn number(text: &str) -> Option<f64> {
    text.replace(',', ".").parse().ok()
}

fn parse_bytes(text: &str) -> Option<(i64, i64)> {
    let groups = captures(&BYTES, text)?;
    let [done, done_unit, total, total_unit] = groups.as_slice() else { return None };
    let bytes = |value: &str, unit: &str| Some((number(value)? * multiplier(unit)?).round() as i64);
    Some((bytes(done, done_unit)?, bytes(total, total_unit)?))
}

/// Decimal units, as Xcode prints them (8,321,588,736 B is "8.32 GB").
fn multiplier(unit: &str) -> Option<f64> {
    match unit.to_uppercase().as_str() {
        "B" => Some(1.0),
        "KB" => Some(1e3),
        "MB" => Some(1e6),
        "GB" => Some(1e9),
        "TB" => Some(1e12),
        _ => None,
    }
}

/// Maps how `xcodebuild -downloadPlatform` ended to one of Trail's failure classes. The raw code and
/// text are for the debug log only; the user sees the class.
pub fn classify_download_failure(
    exit_code: Option<i32>,
    stderr_tail: &str,
    tool_missing: bool,
) -> PlatformSetupFailureClass {
    let text = stderr_tail.to_lowercase();
    let says = |needles: &[&str]| needles.iter().any(|needle| text.contains(needle));
    if tool_missing || exit_code == Some(127) || says(&["unable to find utility", "xcodebuild: command not found"]) {
        return PlatformSetupFailureClass::Tool;
    }
    if says(&["enospc", "not enough space", "no space left", "not enough free"]) {
        return PlatformSetupFailureClass::Disk;
    }
    if says(&["-1001", "timed out"]) {
        return PlatformSetupFailureClass::Timeout;
    }
    if is_server_error(&text) {
        return PlatformSetupFailureClass::Server;
    }
    if says(&[
        "-1009",
        "-1005",
        "not connected to the internet",
        "connection was lost",
        "network connection",
        "internet connection appears to be offline",
    ]) {
        return PlatformSetupFailureClass::Network;
    }
    PlatformSetupFailureClass::Unknown
}

fn is_server_error(text: &str) -> bool {
    (text.contains("dvtdownloadableerrordomain") && matches(&SERVER_CODE, text))
        || matches(&SERVER_STATUS, text)
        || matches(&SERVER_PHRASE, text)
}
