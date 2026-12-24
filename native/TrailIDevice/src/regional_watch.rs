//! The regional-change channel of a physical iPhone (ABI 15): the device's own syslog, filtered here, becomes one
//! `{"kind":"element","value":{"name":"language|region|timeZone"}}` per change of language, region or time zone.
//!
//! Why the syslog: the iPhone relays no Darwin notification for these settings (probed on iOS 27.3: the
//! notification proxy stayed silent for `environment-locale-region-*`, `com.apple.language.changed` and
//! `com.apple.system.timezone` while `Locale` changed), but the processes that react log it. A time zone changed
//! from outside Trail is the unproven one: `timed` logs the zone of each source, and only Trail's own writes were seen.
//! The filter runs on the generation thread, never in Swift: of the hundreds of lines a second the relay can carry, only
//! a handful matter.
//!
//! The markers are the system's own log lines (one per setting) and belong to iOS 27.x; a build that does not print
//! them, or prints them as debug lines, is covered by the reads that follow every change made through Trail and by the
//! ones a subscription makes, when it starts and every 30 s.

use std::ffi::{c_char, c_void};
use std::sync::Arc;
use std::time::{Duration, Instant};

use idevice::IdeviceError;
use idevice::services::os_trace_relay::{OsTraceLog, OsTraceRelayClient, OsTraceRelayReceiver};
use serde_json::json;
use tokio::task::JoinHandle;

use crate::generation::TrailIDeviceGeneration;
use crate::tools::{ChannelShared, ChannelSink, ToolsCommand, TrailIDeviceChannel, TrailIDeviceChannelCallback, failure};
use crate::tools_channel::open_event_channel;

/// One setting changing is logged by several processes at once and a change set writes several keys: one event per
/// setting inside this window is enough, the reader reads everything again.
const COALESCE: Duration = Duration::from_millis(400);
/// Packets that do not decode in a row before the stream is given up (the packet itself was read whole).
const MAX_CONSECUTIVE_MALFORMED: u32 = 20;

/// Which setting a log line says changed, by the process that logged it and the line it logged. `None` for every
/// other line (nearly all of them).
pub(crate) fn classify(log: &OsTraceLog) -> Option<&'static str> {
    let category = log.label.as_ref().map_or("", |label| label.category.as_str());
    classify_line(process_name(&log.filename), category, &log.message)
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

/// Asks for the lines of every process but the debug ones. With them the device's log service falls behind the whole
/// device: after a watch of 3 s, everything else it is asked took 5 to 20 times longer for some 45 s (iOS 27.3).
pub(crate) async fn start(client: OsTraceRelayClient) -> Result<OsTraceRelayReceiver, IdeviceError> {
    client.start_trace_with(None, false).await
}

async fn run(mut receiver: OsTraceRelayReceiver, sink: ChannelSink, shared: Arc<ChannelShared>) {
    let mut last: [(&'static str, Option<Instant>); 3] = [("language", None), ("region", None), ("timeZone", None)];
    let mut consecutive = 0u32;
    let error = loop {
        match receiver.next().await {
            Ok(log) => {
                consecutive = 0;
                let Some(kind) = classify(&log) else { continue };
                let now = Instant::now();
                let slot = last.iter_mut().find(|(name, _)| *name == kind).map(|(_, at)| at);
                if let Some(at) = slot {
                    if at.is_some_and(|earlier| now.duration_since(earlier) < COALESCE) {
                        continue;
                    }
                    *at = Some(now);
                }
                if !sink.deliver(&shared, &json!({"kind": "element", "value": {"name": kind}})) {
                    return;
                }
            }
            Err(IdeviceError::UnexpectedResponse(_)) if consecutive < MAX_CONSECUTIVE_MALFORMED => consecutive += 1,
            Err(error) => break failure(&error),
        }
    };
    sink.deliver(&shared, &json!({"kind": "ended", "error": {"kind": error.0, "message": error.1}}));
}

/// Starts the whole-device trace on `receiver` and the filtering task.
pub(crate) fn spawn(receiver: OsTraceRelayReceiver, sink: ChannelSink, shared: Arc<ChannelShared>) -> JoinHandle<()> {
    tokio::spawn(run(receiver, sink, shared))
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Opens the regional-change channel: `callback` receives, on the generation thread, one
/// `{"kind":"element","value":{"name":"language|region|timeZone"}}` per change (at most one per setting every 400 ms)
/// and a last `{"kind":"ended","error":null|{"kind":...,"message":...}}`. One `os_trace_relay` connection per channel.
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

    #[tokio::test]
    async fn the_whole_device_is_listened_to_without_debug_lines() {
        let request = crate::logs::tests::relay_request(start).await;
        assert_eq!(request["Pid"].as_signed_integer(), Some(-1));
        assert_eq!(request["StreamFlags"].as_signed_integer(), Some(0x1C));
    }

    #[test]
    fn the_process_is_the_last_path_component() {
        assert_eq!(process_name("/System/Library/CoreServices/SpringBoard.app/SpringBoard"), "SpringBoard");
        assert_eq!(process_name("timed"), "timed");
    }
}
