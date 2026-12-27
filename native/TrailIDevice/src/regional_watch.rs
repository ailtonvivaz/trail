//! The regional-change channel of a physical iPhone (ABI 15): the device's own syslog, filtered here, becomes one
//! `{"kind":"element","value":{"name":"language|region|timeZone"}}` per change of language, region or time zone.
//!
//! Why the syslog: the iPhone relays no Darwin notification for these settings (probed on iOS 27.3: the
//! notification proxy stayed silent for `environment-locale-region-*`, `com.apple.language.changed` and
//! `com.apple.system.timezone` while `Locale` changed), but the processes that react log it. A time zone changed
//! from outside Trail is the unproven one: `timed` logs the zone of each source, and only Trail's own writes were seen.
//! Only the processes that log a change are followed, on the stream the generation's log readers share (`log_share`):
//! one of them alone would stay held on the device after it closed, because `timed` rarely has a line to write.
//!
//! The markers are the system's own log lines (one per setting) and belong to iOS 27.x; a build that does not print
//! them, or prints them as debug lines, is covered by the reads that follow every change made through Trail and by the
//! ones a subscription makes, when it starts and every 30 s. So is a process that started again: its stream stays
//! silent until the watch is opened again.

use std::collections::HashMap;
use std::ffi::{c_char, c_void};
use std::sync::Arc;
use std::time::Duration;

use serde_json::{Value as Json, json};
use tokio::sync::mpsc;
use tokio::task::{JoinHandle, JoinSet};
use tokio::time::Instant;

use crate::generation::{Failure, TrailIDeviceGeneration};
use crate::log_share::Followed;
use crate::logs::LogRecord;
use crate::tools::{ChannelShared, ChannelSink, ToolsCommand, TrailIDeviceChannel, TrailIDeviceChannelCallback};
use crate::tools_channel::open_event_channel;

/// One setting changing is logged by several processes at once and a change set writes several keys: one event per
/// setting inside this window is enough, the reader reads everything again.
const COALESCE: Duration = Duration::from_millis(400);
/// A language change restarts SpringBoard some 5 s later, and other processes: the watch ends once they are back, for
/// its owner to open it again on the new ones.
const RESTART: Duration = Duration::from_secs(15);
/// The processes whose lines tell a change (`classify_line`).
pub(crate) const PROCESSES: [&str; 3] = ["SpringBoard", "chronod", "timed"];

/// Which setting a log line says changed, by the process that logged it and the line it logged. `None` for every
/// other line (nearly all of them).
fn classify(record: &LogRecord) -> Option<&'static str> {
    classify_line(process_name(&record.path), record.category.as_deref().unwrap_or(""), &record.message)
}

fn classify_line(process: &str, category: &str, message: &str) -> Option<&'static str> {
    match process {
        // SpringBoard restarts itself ~5 s later; this line is the first sign of a language change.
        "SpringBoard" if message.starts_with("Preferred languages have changed") => Some("language"),
        // The widget daemon rebuilds every descriptor when the locale changes (a region or a language change, probed
        // on iOS 27.3): the one line of the relay that follows a `Locale` write. The notifyd line
        // `environment-locale-region-*` the classic syslog prints is not in this stream.
        "chronod" if category == "descriptor" && message.starts_with("Locale for existing descriptor") => Some("region"),
        // `timed` takes the zone from its sources (lockdown, location, network) and logs each.
        "timed" if message.starts_with("Received timezone") => Some("timeZone"),
        _ => None,
    }
}

/// The process name: the last component of the executable path.
fn process_name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

/// The pids to follow, among the device's processes (pid and executable).
pub(crate) fn followed<'a>(processes: impl Iterator<Item = (u32, &'a str)>) -> Vec<u32> {
    processes.filter(|(_, executable)| PROCESSES.contains(&process_name(executable))).map(|(pid, _)| pid).collect()
}

/// A setting that changed, or what ended the stream.
type Told = Result<&'static str, Failure>;

/// Tells what the followed processes log, until the stream ends.
async fn read(mut followed: Followed, tell: mpsc::Sender<Told>) {
    while let Some(record) = followed.entries.recv().await {
        let Some(kind) = classify(&record) else { continue };
        if tell.send(Ok(kind)).await.is_err() {
            return;
        }
    }
    if let Some(failure) = followed.failure() {
        // Nobody left to tell: the watch ended first.
        let _ = tell.send(Err(failure)).await;
    }
}

/// Delivers what the processes tell, until a stream ends or a language change makes the watch start again.
async fn relay(mut told: mpsc::Receiver<Told>, sink: ChannelSink, shared: &ChannelShared) {
    let mut delivered: HashMap<&'static str, Instant> = HashMap::new();
    let mut restart = None;
    let error = loop {
        let heard = match restart {
            Some(at) => tokio::time::timeout_at(at, told.recv()).await.unwrap_or(None),
            None => told.recv().await,
        };
        match heard {
            Some(Ok(kind)) => {
                let now = Instant::now();
                if kind == "language" {
                    restart.get_or_insert(now + RESTART);
                }
                if delivered.get(kind).is_some_and(|earlier| now.duration_since(*earlier) < COALESCE) {
                    continue;
                }
                delivered.insert(kind, now);
                if !sink.deliver(shared, &json!({"kind": "element", "value": {"name": kind}})) {
                    return;
                }
            }
            Some(Err((kind, message))) => {
                break json!({"kind": kind, "message": message});
            }
            None => break Json::Null,
        }
    };
    sink.deliver(shared, &json!({"kind": "ended", "error": error}));
}

/// Starts the task that filters the lines of the followed processes. It stops following when it ends.
pub(crate) fn spawn(followed: Followed, sink: ChannelSink, shared: Arc<ChannelShared>) -> JoinHandle<()> {
    tokio::spawn(async move {
        let (tell, told) = mpsc::channel(8);
        // Dropped with this task: the watch can end while the processes still log.
        let mut reader = JoinSet::new();
        reader.spawn(read(followed, tell));
        relay(told, sink, &shared).await;
    })
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Opens the regional-change channel: `callback` receives, on the generation thread, one
/// `{"kind":"element","value":{"name":"language|region|timeZone"}}` per change (at most one per setting every 400 ms)
/// and a last `{"kind":"ended","error":null|{"kind":...,"message":...}}`; without an error some 15 s after a language
/// change, which restarts the processes it follows: open it again.
/// Callback, `context` and close rules as for `trail_idevice_generation_coredevice_stream_open`; end it with
/// `trail_idevice_channel_close`. `*out_json` is `{"ok":true,"error":null}` or an error. Returns NULL on failure.
/// Blocks (bounded to ~25 s).
///
/// # Safety
/// `generation` null or live; `out_json` a valid pointer; `context` valid until `trail_idevice_channel_close`
/// returns, or until this call returns NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_regional_watch_open(
    generation: *const TrailIDeviceGeneration,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceChannel {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    if unsafe { generation.as_ref() }.is_none() {
        return std::ptr::null_mut();
    }
    unsafe {
        open_event_channel(generation, callback, context, out_json, |sink, shared, reply| {
            ToolsCommand::OpenRegionalWatch { sink, shared, reply }
        })
    }
}

#[cfg(test)]
mod tests {
    use std::ffi::CStr;
    use std::sync::Mutex;

    use super::*;

    #[test]
    fn the_three_settings_are_told_by_their_own_process_and_nothing_else_is() {
        assert_eq!(classify_line("SpringBoard", "", "Preferred languages have changed from '(\n"), Some("language"));
        assert_eq!(
            classify_line("chronod", "descriptor", "Locale for existing descriptor for com.apple.weather.widget: x"),
            Some("region")
        );
        assert_eq!(
            classify_line("timed", "", "Received timezone \"America/New_York\" from \"MobileLockdown\""),
            Some("timeZone")
        );
        // The same words from another process or category, and other lines of the same process, are not changes.
        assert_eq!(classify_line("imagent", "", "Preferred languages have changed"), None);
        assert_eq!(classify_line("chronod", "environment", "Locale for existing descriptor for x"), None);
        assert_eq!(classify_line("SpringBoard", "", "Language changed! while locked? YES"), None);
        assert_eq!(classify_line("timed", "tmls", "syncTimeZone: America/Sao_Paulo"), None);
    }

    #[test]
    fn only_the_processes_that_log_a_change_are_followed() {
        let processes = [
            (1, "file:///sbin/launchd"),
            (37, "file:///System/Library/CoreServices/SpringBoard.app/SpringBoard"),
            (76, "file:///usr/libexec/timed"),
            (120, "/System/Library/PrivateFrameworks/ChronoCore.framework/Support/chronod"),
            (412, "file:///private/var/containers/Bundle/Application/ABC/Example.app/Example"),
        ];
        assert_eq!(followed(processes.into_iter()), [37, 76, 120]);
    }

    unsafe extern "C" fn record(context: *mut c_void, event: *const c_char) {
        let events = unsafe { &*context.cast::<Mutex<Vec<String>>>() };
        events.lock().unwrap().push(unsafe { CStr::from_ptr(event) }.to_str().unwrap().to_owned());
    }

    /// What the watch delivers for `told`, each entry with the milliseconds waited before it.
    async fn delivered(told: Vec<(u64, Told)>) -> (Vec<Json>, Duration) {
        let events: Mutex<Vec<String>> = Mutex::default();
        let sink = ChannelSink::new(Some(record), (&raw const events).cast_mut().cast());
        let (tell, heard) = mpsc::channel(8);
        let shared = ChannelShared::new();
        let began = Instant::now();
        let telling = async {
            for (wait, line) in told {
                tokio::time::sleep(Duration::from_millis(wait)).await;
                tell.send(line).await.unwrap();
            }
            // The streams stay open.
            tell.closed().await;
        };
        tokio::join!(relay(heard, sink, &shared), telling);
        let events = events.lock().unwrap().iter().map(|event| serde_json::from_str(event).unwrap()).collect();
        (events, began.elapsed())
    }

    fn change(name: &str) -> Json {
        json!({"kind": "element", "value": {"name": name}})
    }

    #[tokio::test(start_paused = true)]
    async fn a_burst_is_one_change_and_a_language_change_ends_the_watch_once_the_processes_are_back() {
        let told = vec![(0, Ok("region")), (100, Ok("region")), (100, Ok("language")), (500, Ok("region"))];
        let (events, lasted) = delivered(told).await;
        let ended = json!({"kind": "ended", "error": null});
        assert_eq!(events, [change("region"), change("language"), change("region"), ended]);
        assert_eq!(lasted, Duration::from_millis(200) + RESTART);
    }

    #[tokio::test(start_paused = true)]
    async fn a_stream_that_fails_ends_the_watch_with_its_failure() {
        let lost = ("unavailable", "the connection was reset".to_string());
        let (events, _) = delivered(vec![(0, Ok("timeZone")), (60_000, Err(lost))]).await;
        assert_eq!(events[0], change("timeZone"));
        assert_eq!((&events[1]["kind"], &events[1]["error"]["kind"]), (&json!("ended"), &json!("unavailable")));
    }

    #[test]
    fn the_process_is_the_last_path_component() {
        assert_eq!(process_name("/System/Library/CoreServices/SpringBoard.app/SpringBoard"), "SpringBoard");
        assert_eq!(process_name("timed"), "timed");
    }
}
