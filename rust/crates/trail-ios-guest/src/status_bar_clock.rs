//! The custom time Trail draws on a Simulator's status bar, kept across Sessions and reboots.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use chrono::{DateTime, Duration as TimeDelta, NaiveDateTime, SecondsFormat, TimeZone as _, Timelike as _, Utc};
use chrono_tz::Tz;
use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, OwnedTask, TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::regional::IosSimulatorRegionalRecordFiles;

pub(crate) static LOG: Logger = Logger::new(Area::Ios, "regional.status-bar");

/// Unix seconds of 2001-01-01, the reference the record's dates count from.
const REFERENCE_UNIX_SECONDS: f64 = 978_307_200.0;

/// Draws and clears the time on a booted Simulator's status bar.
#[async_trait]
pub trait IosSimulatorStatusBarOverriding: Send + Sync {
    /// Replaces the status bar's time with `text`, an ISO 8601 time with milliseconds
    /// ([`IosSimulatorStatusBarClock::text`]).
    async fn override_time(&self, text: &str, udid: &str) -> TrailResult<()>;
    /// Puts the device's own time back on the status bar, leaving any other override in place.
    async fn clear_time(&self, udid: &str) -> TrailResult<()>;
}

/// The bar does not keep time by itself, so the record holds the moment the time was set: the
/// time shown is `custom_time` plus what has passed on the Mac since `set_at`.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IosSimulatorStatusBarTimeRecord {
    #[serde(with = "reference_date")]
    pub custom_time: SystemTime,
    #[serde(with = "reference_date")]
    pub set_at: SystemTime,
    /// IANA zone the time is shown in: the device's.
    pub time_zone: String,
}

impl IosSimulatorStatusBarTimeRecord {
    /// The time the bar should show at `now`.
    pub fn shown_time(&self, now: SystemTime) -> SystemTime {
        match now.duration_since(self.set_at) {
            Ok(passed) => self.custom_time + passed,
            Err(before) => self.custom_time - before.duration(),
        }
    }
}

/// Seconds since 2001-01-01 as a number.
mod reference_date {
    use std::time::{Duration, SystemTime, UNIX_EPOCH};

    use serde::{Deserialize as _, Deserializer, Serializer, de::Error as _};

    use super::{REFERENCE_UNIX_SECONDS, unix_seconds};

    pub(super) fn serialize<S: Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_f64(unix_seconds(*date) - REFERENCE_UNIX_SECONDS)
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        let seconds = f64::deserialize(deserializer)? + REFERENCE_UNIX_SECONDS;
        let span = Duration::try_from_secs_f64(seconds.abs()).map_err(D::Error::custom)?;
        let date = if seconds < 0.0 { UNIX_EPOCH.checked_sub(span) } else { UNIX_EPOCH.checked_add(span) };
        date.ok_or_else(|| D::Error::custom("the date is out of range"))
    }
}

fn unix_seconds(date: SystemTime) -> f64 {
    match date.duration_since(UNIX_EPOCH) {
        Ok(after) => after.as_secs_f64(),
        Err(before) => -before.duration().as_secs_f64(),
    }
}

pub type StatusBarNow = Arc<dyn Fn() -> SystemTime + Send + Sync>;

struct Inner {
    files: IosSimulatorRegionalRecordFiles<IosSimulatorStatusBarTimeRecord>,
    overriding: Arc<dyn IosSimulatorStatusBarOverriding>,
    now: StatusBarNow,
    /// The Mac's zone: CoreSimulator writes an ISO time in it.
    host_time_zone: Tz,
    /// The minute loop of each device, owned by the Session generation that started it.
    tickers: Mutex<HashMap<DeviceId, (u64, OwnedTask<()>)>>,
}

/// The custom status bar time of each Simulator: draws it in process through CoreSimulator, draws
/// it again on every minute while a Session is open on the device, and puts it back when a Session
/// opens or SpringBoard restarted.
///
/// One instance per daemon (clones share it), shared by the adapter (Session open and close) and
/// the tools provider (get and set).
#[derive(Clone)]
pub struct IosSimulatorStatusBarClock {
    inner: Arc<Inner>,
}

impl IosSimulatorStatusBarClock {
    pub fn new(data_directory: &Path) -> Self {
        Self::with_dependencies(
            data_directory,
            Arc::new(crate::core_simulator_status_bar::IosSimulatorCoreSimulatorStatusBar::default()),
            Arc::new(SystemTime::now),
            host_time_zone(),
        )
    }

    pub fn with_dependencies(
        data_directory: &Path,
        overriding: Arc<dyn IosSimulatorStatusBarOverriding>,
        now: StatusBarNow,
        host_time_zone: Tz,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                files: IosSimulatorRegionalRecordFiles::with_prefix(data_directory, "status-bar-time"),
                overriding,
                now,
                host_time_zone,
                tickers: Mutex::default(),
            }),
        }
    }

    /// The time the bar shows now, `None` when it shows the device's own.
    pub fn shown_time(&self, device_id: &DeviceId) -> Option<SystemTime> {
        self.record(device_id).map(|record| record.shown_time((self.inner.now)()))
    }

    /// Draws `custom_time` on the bar from now on, in the device's `time_zone`, and keeps it
    /// moving while the Session `generation` is open.
    pub async fn set(
        &self,
        custom_time: SystemTime,
        time_zone: &str,
        device_id: &DeviceId,
        generation: u64,
    ) -> TrailResult<()> {
        let record = IosSimulatorStatusBarTimeRecord {
            custom_time,
            set_at: (self.inner.now)(),
            time_zone: time_zone.to_owned(),
        };
        self.draw(&record, device_id).await?;
        self.save(&record, device_id)?;
        // A new time moves the minute boundary the running loop sleeps toward.
        self.start_ticking(device_id, generation, true);
        Ok(())
    }

    /// Writes the time again in the device's new zone, keeping the time itself. Nothing when the
    /// bar shows the device's own time.
    pub async fn reformat(&self, time_zone: &str, device_id: &DeviceId) -> TrailResult<()> {
        let Some(current) = self.record(device_id) else { return Ok(()) };
        let record = IosSimulatorStatusBarTimeRecord { time_zone: time_zone.to_owned(), ..current };
        self.draw(&record, device_id).await?;
        self.save(&record, device_id)?;
        // The zone can move the boundary (half-hour zones): the loop sleeps to the new one.
        let running = self.tickers().get(device_id).map(|(generation, _)| *generation);
        if let Some(generation) = running {
            self.start_ticking(device_id, generation, true);
        }
        Ok(())
    }

    /// Puts the device's own time back on the bar and forgets the custom one.
    pub async fn clear(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.stop_ticking(device_id);
        self.inner.overriding.clear_time(device_id.native_identifier()).await?;
        self.inner.files.remove(device_id).map_err(|error| record_failed(&error))
    }

    /// A Session opened on the device: draws the recorded time (a reboot drops it) and keeps it
    /// moving. Best effort: a failure is logged and `regional get` still reports the record.
    pub async fn resume(&self, device_id: &DeviceId, generation: u64) {
        let Some(record) = self.record(device_id) else { return };
        match self.draw(&record, device_id).await {
            Ok(()) => self.start_ticking(device_id, generation, false),
            Err(error) => LOG.notice(
                "Could not put the status bar time back",
                &[("device", LogValue::id(device_id.as_str())), ("cause", LogValue::error(&error))],
            ),
        }
    }

    /// The device's Session `generation` closed: the bar keeps the last time drawn and stops
    /// moving. A newer Session's loop is left alone.
    pub fn suspend(&self, device_id: &DeviceId, generation: u64) {
        let mut tickers = self.tickers();
        if tickers.get(device_id).is_some_and(|(running, _)| *running == generation) {
            tickers.remove(device_id);
        }
    }

    /// Whether the minute loop runs for the device.
    pub fn is_ticking(&self, device_id: &DeviceId) -> bool {
        self.tickers().contains_key(device_id)
    }

    /// Draws the time for the minute the bar is in now. One tick of the minute loop.
    pub async fn tick(&self, device_id: &DeviceId) -> TrailResult<()> {
        let Some(record) = self.record(device_id) else {
            self.stop_ticking(device_id);
            return Ok(());
        };
        self.draw(&record, device_id).await
    }

    /// What CoreSimulator takes to draw `date` as "HH:mm" in the device's `time_zone`.
    ///
    /// Its text form refuses minute 00 ("12:00", "9:00": EINVAL) and pads a one-digit hour, so
    /// Trail always sends an ISO time with milliseconds, which CoreSimulator draws as "HH:mm" in
    /// the Mac's zone: the device's wall-clock hour and minute, placed in the Mac's zone. The
    /// language's 12-hour form cannot be drawn (measured on iOS 27.2).
    pub fn text(date: SystemTime, time_zone: &str, host_time_zone: Tz) -> String {
        let device = time_zone.parse::<Tz>().unwrap_or(host_time_zone);
        let date = DateTime::<Utc>::from(date);
        let wall = date.with_timezone(&device).naive_local();
        let wall = wall.with_second(0).and_then(|wall| wall.with_nanosecond(0)).unwrap_or(wall);
        let placed = place(wall, host_time_zone).unwrap_or(date);
        placed.to_rfc3339_opts(SecondsFormat::Millis, true)
    }

    /// Seconds from `shown` to the next minute boundary of the time shown.
    pub fn seconds_to_next_minute(shown: SystemTime) -> f64 {
        let seconds = unix_seconds(shown) - REFERENCE_UNIX_SECONDS;
        let next = (seconds / 60.0).floor() * 60.0 + 60.0;
        (next - seconds).max(0.05)
    }

    fn tickers(&self) -> MutexGuard<'_, HashMap<DeviceId, (u64, OwnedTask<()>)>> {
        self.inner.tickers.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn record(&self, device_id: &DeviceId) -> Option<IosSimulatorStatusBarTimeRecord> {
        match self.inner.files.load(device_id) {
            Ok(record) => record,
            Err(error) => {
                LOG.notice(
                    "Unreadable status bar time record",
                    &[("device", LogValue::id(device_id.as_str())), ("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }

    fn save(&self, record: &IosSimulatorStatusBarTimeRecord, device_id: &DeviceId) -> TrailResult<()> {
        self.inner.files.save(record, device_id).map_err(|error| record_failed(&error))
    }

    async fn draw(&self, record: &IosSimulatorStatusBarTimeRecord, device_id: &DeviceId) -> TrailResult<()> {
        let text = Self::text(record.shown_time((self.inner.now)()), &record.time_zone, self.inner.host_time_zone);
        self.inner.overriding.override_time(&text, device_id.native_identifier()).await
    }

    /// Starts the minute loop for `generation`. A loop already running for the same generation is
    /// kept, unless `restart` (the time it sleeps toward is stale).
    fn start_ticking(&self, device_id: &DeviceId, generation: u64, restart: bool) {
        let mut tickers = self.tickers();
        if tickers.get(device_id).is_some_and(|(running, _)| *running == generation && !restart) {
            return;
        }
        let task = OwnedTask::spawn(tick_every_minute(Arc::downgrade(&self.inner), device_id.clone(), generation));
        tickers.insert(device_id.clone(), (generation, task));
    }

    fn stop_ticking(&self, device_id: &DeviceId) {
        self.tickers().remove(device_id);
    }
}

async fn tick_every_minute(inner: Weak<Inner>, device_id: DeviceId, generation: u64) {
    loop {
        let shown = inner.upgrade().and_then(|inner| IosSimulatorStatusBarClock { inner }.shown_time(&device_id));
        let Some(shown) = shown else { return };
        let wait = Duration::from_secs_f64(IosSimulatorStatusBarClock::seconds_to_next_minute(shown));
        tokio::time::sleep(wait).await;
        let Some(inner) = inner.upgrade() else { return };
        let clock = IosSimulatorStatusBarClock { inner };
        if let Err(error) = clock.tick(&device_id).await {
            // The device stopped or CoreSimulator went away: the next Session resumes it.
            LOG.debug(
                "Status bar time tick failed; stopping",
                &[("device", LogValue::id(device_id.as_str())), ("cause", LogValue::error(&error))],
            );
            clock.suspend(&device_id, generation);
            return;
        }
    }
}

/// The Mac's zone; UTC when it cannot be read.
fn host_time_zone() -> Tz {
    match iana_time_zone::get_timezone() {
        Ok(name) => name.parse().unwrap_or_else(|_| {
            LOG.debug("The Mac's time zone is not one Trail knows", &[("zone", LogValue::private(&name))]);
            Tz::UTC
        }),
        Err(error) => {
            LOG.debug("Could not read the Mac's time zone", &[("cause", LogValue::error(&error))]);
            Tz::UTC
        }
    }
}

/// The instant a wall-clock time is in `zone`. One the zone skips (spring forward) lands an hour
/// later, so the bar shows one odd minute at most twice a year.
fn place(wall: NaiveDateTime, zone: Tz) -> Option<DateTime<Utc>> {
    zone.from_local_datetime(&wall)
        .earliest()
        .or_else(|| zone.from_local_datetime(&(wall + TimeDelta::hours(1))).earliest())
        .map(|placed| placed.with_timezone(&Utc))
}

fn record_failed(error: &std::io::Error) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The status bar time record could not be written.")
        .detail("cause", error.to_string())
}
