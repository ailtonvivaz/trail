//! Watches one running Android device (emulator or physical) for crashes. Reads only; controls
//! nothing.
//!
//! One `adb logcat` stream over the `crash`, `main` and `system` buffers, filtered on the device to
//! the four tags [`AndroidCrashLogReader`] reads. After a death, dropbox is read a few times until
//! the system's report lands (seconds later, measured), and each new entry is a report.

use std::collections::{BTreeSet, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use chrono::FixedOffset;
use futures_util::future::BoxFuture;
use tokio_util::sync::CancellationToken;
use trail_android::command::{AndroidCommand, CommandRunner, SharedCommandRunner};
use trail_android::{AndroidLogLineSource, AndroidLogSourceEvent, command_failure};
use trail_application::{ApplicationConnection, InstalledApplication};
use trail_base::{
    Buffering, DeviceNamespace, EventSender, SharedClock, TrailError, TrailErrorCode, TrailResult, event_stream,
    monotonic_deadline,
};
use trail_diagnostics::{
    CrashDiscovery, CrashEvidence, CrashEvidenceProvider, CrashEvidenceSubscription, CrashSystemReport,
    CrashWatchTarget, LogBackfillLimits, LogEntry, LogFollowLimits,
};
use trail_logging::LogValue;
use trail_session::PassiveSessionAccess;

use super::android_dropbox_parser::LOG;
use super::{AndroidCrashLogReader, AndroidDropboxParser};
use crate::backing::{AndroidToolsBacking, AndroidToolsPlatform};
use crate::logs::{AndroidLogBackfillParser, AndroidLogFollowLine, AndroidLogcatTime};
use crate::text::head;

/// When dropbox is read after a death; the report usually lands within seconds.
const DROPBOX_READ_DELAYS: [Duration; 4] =
    [Duration::from_secs(2), Duration::from_secs(5), Duration::from_secs(10), Duration::from_secs(20)];
/// When dropbox is read after an `ANR in` line: the system adds the entry before it prints the line
/// (measured, Android 16: 5 ms), so the first read comes at once and the touch that raised the ANR
/// can still answer with it.
const ANR_DROPBOX_READ_DELAYS: [Duration; 4] =
    [Duration::from_millis(500), Duration::from_secs(2), Duration::from_secs(5), Duration::from_secs(10)];
/// A block in progress is closed after this much quiet.
const FLUSH_AFTER_QUIET: Duration = Duration::from_millis(300);
/// Reads close together are one read.
const DROPBOX_READ_COALESCING: Duration = Duration::from_secs(1);

/// The device's adb route.
#[derive(Clone)]
struct Target {
    serial: String,
    adb_path: PathBuf,
    command_runner: SharedCommandRunner,
}

struct Watcher {
    target: Target,
    clock: SharedClock,
    output: EventSender<TrailResult<CrashEvidence>>,
    reader: AndroidCrashLogReader,
    seen_reports: HashSet<String>,
    /// When dropbox is read next, one entry per pending read of every death or ANR seen, in order. A
    /// new death adds its reads and never pushes back one already due: Android logs a death for
    /// every process it reclaims, and a busy device would otherwise never read.
    dropbox_deadlines: Vec<u64>,
}

impl Watcher {
    async fn run(mut self, mut source: AndroidLogLineSource, stopped: CancellationToken) {
        let parser = AndroidLogBackfillParser;
        let clock = self.clock.clone();
        let mut flush_at: Option<u64> = None;
        // One dropbox read at a time, beside the log: a slow read never holds the lines back.
        let mut reading: Option<BoxFuture<'static, TrailResult<Vec<CrashSystemReport>>>> = None;
        let outcome = loop {
            let next_read = self.dropbox_deadlines.first().copied().filter(|_| reading.is_none());
            tokio::select! {
                biased;
                () = stopped.cancelled() => break None,
                event = source.events.next() => match event {
                    Ok(Some(AndroidLogSourceEvent::Line(raw))) => {
                        let line = parser.parse_follow_line(&raw, LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES);
                        if let AndroidLogFollowLine::Entry(entry) = line {
                            self.read(&entry);
                            flush_at = Some(monotonic_deadline(FLUSH_AFTER_QUIET, clock.now()));
                        }
                    }
                    Ok(Some(AndroidLogSourceEvent::Dropped { .. })) => {}
                    Ok(None) => break Some(Ok(())),
                    Err(error) => break Some(Err(error)),
                },
                () = clock.sleep_until(flush_at.unwrap_or(u64::MAX)), if flush_at.is_some() => {
                    flush_at = None;
                    let evidence = self.reader.flush(SystemTime::now());
                    self.publish(evidence);
                }
                () = clock.sleep_until(next_read.unwrap_or(u64::MAX)), if next_read.is_some() => {
                    let now = clock.now();
                    self.dropbox_deadlines.retain(|deadline| *deadline > now);
                    reading = Some(Box::pin(recent_reports(self.target.clone())));
                }
                reports = async {
                    match &mut reading {
                        Some(reading) => reading.await,
                        None => std::future::pending().await,
                    }
                } => {
                    reading = None;
                    match reports {
                        Ok(reports) => self.publish_reports(reports),
                        Err(error) => LOG.debug(
                            "Dropbox read failed",
                            &[
                                ("device", LogValue::id(&self.target.serial)),
                                ("error", LogValue::error(&error)),
                            ],
                        ),
                    }
                }
            }
        };
        // The monitor reopens the watch (backoff) when the stream ends.
        if let Some(outcome) = outcome {
            let evidence = self.reader.flush(SystemTime::now());
            self.publish(evidence);
            if let Err(error) = outcome {
                LOG.debug(
                    "Android crash log stream ended",
                    &[("device", LogValue::id(&self.target.serial)), ("error", LogValue::error(&error))],
                );
                self.output.send(Err(error));
            }
        }
        self.output.finish();
        source.close().await;
    }

    fn read(&mut self, entry: &LogEntry) {
        let evidence = self.reader.read(entry, SystemTime::now());
        self.publish(evidence);
        // An ANR leaves the process alive: no death schedules the read, so the declaration does.
        if AndroidCrashLogReader::anr_declared_process(entry).is_some() {
            self.schedule_dropbox_reads(&ANR_DROPBOX_READ_DELAYS);
        }
    }

    fn publish(&mut self, evidence: Vec<CrashEvidence>) {
        for item in evidence {
            let is_death = matches!(item, CrashEvidence::ProcessExited(_) | CrashEvidence::LogSignal(_));
            self.output.send(Ok(item));
            if is_death {
                self.schedule_dropbox_reads(&DROPBOX_READ_DELAYS);
            }
        }
    }

    /// Every death gets its full window of reads; reads that fall within a second of one already
    /// pending are that read.
    fn schedule_dropbox_reads(&mut self, delays: &[Duration]) {
        let now = self.clock.now();
        let coalescing = DROPBOX_READ_COALESCING.as_nanos() as u64;
        for delay in delays {
            let at = monotonic_deadline(*delay, now);
            if !self.dropbox_deadlines.iter().any(|pending| pending.abs_diff(at) < coalescing) {
                self.dropbox_deadlines.push(at);
            }
        }
        self.dropbox_deadlines.sort_unstable();
    }

    /// What was there before the watch began is history, read by `history`: the watch starts with
    /// those ids already seen (no clock compare: the guest's can drift).
    fn publish_reports(&mut self, reports: Vec<CrashSystemReport>) {
        for report in reports {
            if self.seen_reports.contains(&report.system_report_id) {
                continue;
            }
            let id = report.system_report_id.clone();
            let evidence = CrashEvidence::SystemReport(Box::new(report), CrashDiscovery::Live);
            if !AndroidCrashLogReader::is_trail_helper(&evidence) {
                self.seen_reports.insert(id);
                self.output.send(Ok(evidence));
            }
        }
    }
}

/// Only the days a fresh report can carry (a minute back, for a death just before midnight): the
/// whole dropbox can be megabytes, and these reads repeat after each death.
async fn recent_reports(target: Target) -> TrailResult<Vec<CrashSystemReport>> {
    let (_, time_zone) = guest_clock(&target.serial, &target.adb_path, &target.command_runner).await?;
    let now = SystemTime::now();
    let days: BTreeSet<String> = [now - Duration::from_secs(60), now]
        .into_iter()
        .map(|date| AndroidDropboxParser::day(date, time_zone))
        .collect();
    let mut reports = Vec::new();
    for day in days {
        reports.extend(target.dropbox_reports(Some(&day)).await?);
    }
    Ok(reports)
}

impl Target {
    /// Dropbox's crash reports: all of them, or one device-local day's (`YYYY-MM-DD`).
    ///
    /// Dropbox prints every entry in the zone the device has now, and a report's id carries its
    /// time: each dump is read with the offset printed beside it, so an entry keeps its id when the
    /// device changes zone.
    async fn dropbox_reports(&self, day: Option<&str>) -> TrailResult<Vec<CrashSystemReport>> {
        // One call; per tag, an unwrapped base64 line (see `AndroidDropboxParser::dump_script`).
        let script = format!("date +%z; {}", AndroidDropboxParser::dump_script(day));
        let mut command = AndroidCommand::new(&self.adb_path, ["-s", self.serial.as_str(), "shell", script.as_str()]);
        // 16 MiB of dump, as base64.
        command.output_limit_bytes = 24 * 1_024 * 1_024;
        let result = self
            .command_runner
            .run(command, Duration::from_secs(20))
            .await
            .map_err(|error| command_failure(&error, "android-dropbox-read"))?;
        let printed = result.standard_output.split_once('\n').and_then(|(zone, dumps)| Some((time_zone(zone)?, dumps)));
        let Some((time_zone, dumps)) = printed.filter(|_| result.termination.succeeded()) else {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Could not read the Android device's dropbox.",
            )
            .retryable(true)
            .detail("serial", self.serial.as_str())
            .detail("stderr", head(&result.standard_error, 4_096)));
        };
        let captured_at = SystemTime::now();
        Ok(AndroidDropboxParser::tag_dumps(dumps)
            .into_iter()
            .flat_map(|(tag, dump)| AndroidDropboxParser.parse(&dump, Some(&tag), time_zone, captured_at))
            .collect())
    }
}

/// `date +%s.%3N; date +%z` on the guest: the logcat start fence and the device's offset, from the
/// device's own clock.
async fn guest_clock(
    serial: &str,
    adb_path: &Path,
    command_runner: &SharedCommandRunner,
) -> TrailResult<(String, FixedOffset)> {
    let mut command = AndroidCommand::new(adb_path, ["-s", serial, "shell", "date +%s.%3N; date +%z"]);
    command.output_limit_bytes = 64 * 1_024;
    let result = command_runner
        .run(command, Duration::from_secs(10))
        .await
        .map_err(|error| command_failure(&error, "android-guest-clock"))?;
    let mut lines = result.standard_output.lines().filter(|line| !line.is_empty());
    let cutoff = lines.next().and_then(|line| AndroidLogcatTime::cutoff_epoch(line, 1));
    let zone = lines.next().and_then(time_zone);
    match (result.termination.succeeded(), cutoff, zone) {
        (true, Some(cutoff), Some(zone)) => Ok((cutoff, zone)),
        _ => {
            Err(TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not read the Android device's clock.")
                .retryable(true)
                .detail("serial", serial)
                .detail("output", head(&result.standard_output, 256)))
        }
    }
}

/// `-0300` / `+0530`.
pub(crate) fn time_zone(offset: &str) -> Option<FixedOffset> {
    let value = offset.trim();
    if value.len() != 5 || !value.is_ascii() {
        return None;
    }
    let (sign, digits) = value.split_at(1);
    let hours: i32 = digits[..2].parse().ok()?;
    let minutes: i32 = digits[2..].parse().ok()?;
    let seconds = hours * 3_600 + minutes * 60;
    match sign {
        "+" => FixedOffset::east_opt(seconds),
        "-" => FixedOffset::west_opt(seconds),
        _ => None,
    }
}

#[async_trait]
impl<P: AndroidToolsPlatform> CrashEvidenceProvider<PassiveSessionAccess> for AndroidToolsBacking<P> {
    fn namespace(&self) -> DeviceNamespace {
        self.platform.namespace()
    }

    fn requires_session(&self) -> bool {
        self.platform.watches_crashes_through_session()
    }

    async fn installed_applications(
        &self,
        target: &CrashWatchTarget<PassiveSessionAccess>,
    ) -> TrailResult<Vec<InstalledApplication>> {
        if !self.requires_session() {
            return Ok(Vec::new());
        }
        let session = target.session.as_ref().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The crash watch of a physical Android device needs its Session.",
            )
            .retryable(true)
            .detail("deviceId", target.device_id.as_str())
        })?;
        session
            .with_platform_connection(|connection: Arc<dyn ApplicationConnection>| async move {
                connection.list_installed_applications().await
            })
            .await
    }

    async fn watch(&self, target: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<CrashEvidenceSubscription> {
        let (target, cutoff) = self.crash_target(target).await?;
        // Reports already in dropbox are history, read by `history`.
        let seen_reports =
            target.dropbox_reports(None).await?.into_iter().map(|report| report.system_report_id).collect();
        let mut arguments = vec!["-s", target.serial.as_str(), "logcat", "-v", "threadtime", "-T", cutoff.as_str()];
        arguments.extend(["-b", "crash", "-b", "main", "-b", "system", "-s"]);
        arguments.extend(AndroidCrashLogReader::LOGCAT_FILTER);
        let mut command = AndroidCommand::new(&target.adb_path, arguments);
        command.output_limit_bytes = LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES;
        let source = self
            .log_follower
            .open(command, LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES, LogFollowLimits::MAXIMUM_BUFFERED_EVENTS)
            .await?;

        let (output, events) = event_stream(Buffering::Oldest(256));
        let stopped = CancellationToken::new();
        let on_termination = stopped.clone();
        output.on_termination(move |_| on_termination.cancel());
        let watcher = Watcher {
            target,
            clock: self.clock.clone(),
            output,
            reader: AndroidCrashLogReader::new(),
            seen_reports,
            dropbox_deadlines: Vec::new(),
        };
        // Its own task: it ends by the token, after closing the log's process.
        tokio::spawn(watcher.run(source, stopped.clone()));
        Ok(CrashEvidenceSubscription::new(events, move || {
            stopped.cancel();
            std::future::ready(())
        }))
    }

    async fn history(&self, target: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<Vec<CrashSystemReport>> {
        let (target, _) = self.crash_target(target).await?;
        let mut reports = target.dropbox_reports(None).await?;
        // Trail's own helpers are restarted by the Runtime: never the user's crashes, live or old.
        reports.retain(|report| {
            let evidence = CrashEvidence::SystemReport(Box::new(report.clone()), CrashDiscovery::History);
            !AndroidCrashLogReader::is_trail_helper(&evidence)
        });
        reports.sort_by_key(|report| report.occurred_at);
        Ok(reports)
    }
}

impl<P: AndroidToolsPlatform> AndroidToolsBacking<P> {
    async fn crash_target(&self, target: &CrashWatchTarget<PassiveSessionAccess>) -> TrailResult<(Target, String)> {
        let device_id = &target.device_id;
        let adb_path = self
            .adb_executable_path()
            .filter(|_| device_id.namespace() == self.platform.namespace())
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "The Android crash watcher cannot serve this device.",
                )
                .detail("deviceId", device_id.as_str())
                .cause(TrailErrorCode::HostTransportUnavailable)
            })?;
        let instance = self.platform.crash_watch_instance(device_id).await?;
        let (cutoff, _) = guest_clock(&instance.serial, adb_path, &self.command_runner).await?;
        let target = Target {
            serial: instance.serial,
            adb_path: adb_path.to_owned(),
            command_runner: self.command_runner.clone(),
        };
        Ok((target, cutoff))
    }
}
