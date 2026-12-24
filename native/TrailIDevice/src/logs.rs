//! Logs of a physical iPhone over the generation's tunnel (T1-b, ABI 9): the live stream (`os_trace_relay`,
//! optionally filtered to one pid on the device) and the finite backfill (`CreateArchive`), both through the
//! vendored `OsTraceRelayClient` (feature `syslog_relay`, RSD service `com.apple.os_trace_relay.shim.remote`).
//!
//! The stream is a channel (`TrailIDeviceChannel`, see `tools.rs`) whose events are batches:
//! `{"kind":"element","value":{"entries":[LogRecord JSON],"dropped":n,"malformed":n}}`, then the terminal
//! `{"kind":"ended","error":null|{...}}`. Two tasks on the generation's runtime: a reader that only reads the
//! relay and pushes into a bounded queue (a full queue drops the new entry and counts it: the device is never
//! made to wait, and nothing grows without bound), and the pump that drains the queue in batches and calls the
//! callback. Counts ride on the next batch, so a drop is always told, never silent.
//!
//! The backfill writes the archive the device sends (a tar stream of a `.logarchive`, bounded by `size_limit`) to
//! a file; the daemon unpacks it and reads it with the host's `log show --archive … --style ndjson` (design A, T1-b).
//! Message privacy is the device's: entries of apps without a development profile come with `<private>` in place
//! of dynamic values, and the relay cannot change that; the daemon counts them and tells the reader.

use std::ffi::{c_char, c_void};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use idevice::IdeviceError;
use idevice::services::os_trace_relay::{LogLevel, OsTraceLog, OsTraceRelayClient, OsTraceRelayReceiver};
use serde_json::{Value as Json, json};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;

use crate::generation::{EventSink, Failure, Request, TrailIDeviceGeneration, submit};
use crate::partial_file::{LimitedWriter, PartialFile, limit_failure};
use crate::tools::{
    ChannelShared, ChannelSink, ToolOp, ToolOutput, ToolsCommand, TrailIDeviceChannel, TrailIDeviceChannelCallback,
    error_json, failure, ok_json, run_json, text, write_json,
};

/// Entries the reader may have queued before it starts dropping (and counting) new ones.
const QUEUE_CAPACITY: usize = 4096;
/// Most entries in one batch event.
const MAX_BATCH: usize = 200;
/// Pause after a batch, so a burst gathers into the next one instead of one callback per entry.
const BATCH_PAUSE: Duration = Duration::from_millis(50);
/// Longest message kept per entry; the rest is cut at a character boundary and the entry marked `truncated`.
const MAX_MESSAGE_BYTES: usize = 16 * 1024;
/// Undecodable packets in a row after which the stream ends (a misaligned stream never recovers).
const MAX_CONSECUTIVE_MALFORMED: u32 = 20;
/// Budget of one archive transfer.
const ARCHIVE_TIMEOUT: Duration = Duration::from_secs(120);
/// Largest archive the daemon may ask for (it streams to disk, so this bounds disk, not memory).
const MAX_ARCHIVE_BYTES: u64 = 1024 * 1024 * 1024;
/// How far past its requested `SizeLimit` the device may run before the transfer is aborted (the device rounds to
/// its own chunk boundaries).
const ARCHIVE_OVERSHOOT_BYTES: u64 = 16 * 1024 * 1024;

// ---------------------------------------------------------------------------------------------
// Records

/// One log entry as the daemon receives it (built from the relay's `OsTraceLog`; testable without one).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct LogRecord {
    pid: u32,
    thread_id: u64,
    /// Microseconds since the unix epoch (the relay's device clock, converted by the device).
    timestamp_micros: i64,
    level: &'static str,
    /// The process' main executable path.
    path: String,
    /// The image that emitted the entry.
    image: String,
    subsystem: Option<String>,
    category: Option<String>,
    message: String,
}

fn level_name(level: LogLevel) -> &'static str {
    match level {
        LogLevel::Notice => "notice",
        LogLevel::Info => "info",
        LogLevel::Debug => "debug",
        LogLevel::Error => "error",
        LogLevel::Fault => "fault",
        LogLevel::Other => "other",
    }
}

impl From<OsTraceLog> for LogRecord {
    fn from(log: OsTraceLog) -> Self {
        let (subsystem, category) = match log.label {
            Some(label) => (Some(label.subsystem), Some(label.category)),
            None => (None, None),
        };
        Self {
            pid: log.pid,
            thread_id: log.thread_id,
            timestamp_micros: log.timestamp.and_utc().timestamp_micros(),
            level: level_name(log.level),
            path: log.filename,
            image: log.image_name,
            subsystem,
            category,
            message: log.message,
        }
    }
}

/// `message` cut to at most `max` bytes at a character boundary; whether it was cut.
fn truncate_message(message: &str, max: usize) -> (&str, bool) {
    if message.len() <= max {
        return (message, false);
    }
    let mut end = max;
    while !message.is_char_boundary(end) {
        end -= 1;
    }
    (&message[..end], true)
}

fn record_json(record: &LogRecord) -> Json {
    let (message, truncated) = truncate_message(&record.message, MAX_MESSAGE_BYTES);
    let process = record.path.rsplit('/').next().filter(|name| !name.is_empty()).unwrap_or(&record.path);
    json!({
        "pid": record.pid,
        "threadId": record.thread_id,
        "timestampMicros": record.timestamp_micros,
        "level": record.level,
        "process": process,
        "processPath": record.path,
        "image": record.image,
        "subsystem": record.subsystem,
        "category": record.category,
        "message": message,
        "truncated": truncated,
    })
}

/// The channel event of one batch: its entries plus what was dropped (queue full) or undecodable since the last.
fn batch_event(records: &[LogRecord], dropped: u64, malformed: u64) -> Json {
    json!({"kind": "element", "value": {
        "entries": records.iter().map(record_json).collect::<Vec<_>>(),
        "dropped": dropped,
        "malformed": malformed,
    }})
}

// ---------------------------------------------------------------------------------------------
// Stream

#[derive(Default)]
struct Counters {
    dropped: AtomicU64,
    malformed: AtomicU64,
}

impl Counters {
    /// Takes the counts accumulated since the last call.
    fn take(&self) -> (u64, u64) {
        (self.dropped.swap(0, Ordering::AcqRel), self.malformed.swap(0, Ordering::AcqRel))
    }
}

/// Queues one record; counts a drop when the queue is full. `false` when the pump is gone (stop reading).
fn enqueue(queue: &mpsc::Sender<LogRecord>, record: LogRecord, counters: &Counters) -> bool {
    match queue.try_send(record) {
        Ok(()) => true,
        Err(mpsc::error::TrySendError::Full(_)) => {
            counters.dropped.fetch_add(1, Ordering::AcqRel);
            true
        }
        Err(mpsc::error::TrySendError::Closed(_)) => false,
    }
}

/// Reads the relay until it fails or the pump leaves; the failure that ended it, if any. A packet that does not
/// decode is counted and skipped (the packet was read whole, the stream stays aligned) up to a limit in a row.
async fn read_logs(
    mut receiver: OsTraceRelayReceiver,
    queue: mpsc::Sender<LogRecord>,
    counters: Arc<Counters>,
) -> Option<Failure> {
    let mut consecutive = 0u32;
    loop {
        match receiver.next().await {
            Ok(log) => {
                consecutive = 0;
                if !enqueue(&queue, LogRecord::from(log), &counters) {
                    return None;
                }
            }
            Err(IdeviceError::UnexpectedResponse(_)) if consecutive < MAX_CONSECUTIVE_MALFORMED => {
                consecutive += 1;
                counters.malformed.fetch_add(1, Ordering::AcqRel);
            }
            Err(error) => return Some(failure(&error)),
        }
    }
}

/// A task that is aborted when this is dropped (the pump aborted by the channel close takes its reader with it).
struct ReaderTask(Option<JoinHandle<Option<Failure>>>);

impl ReaderTask {
    async fn finish(mut self) -> Option<Failure> {
        let handle = self.0.take()?;
        match handle.await {
            Ok(outcome) => outcome,
            Err(error) => Some(("other", format!("the log reader ended abnormally: {error}"))),
        }
    }
}

impl Drop for ReaderTask {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

/// Drains `entries` in batches into the callback until the queue closes. `false` when the channel was closed
/// meanwhile (nothing more may be delivered).
async fn pump(
    entries: &mut mpsc::Receiver<LogRecord>,
    counters: &Counters,
    sink: &ChannelSink,
    shared: &ChannelShared,
) -> bool {
    let mut batch = Vec::with_capacity(MAX_BATCH);
    loop {
        batch.clear();
        if entries.recv_many(&mut batch, MAX_BATCH).await == 0 {
            return true;
        }
        let (dropped, malformed) = counters.take();
        if !sink.deliver(shared, &batch_event(&batch, dropped, malformed)) {
            return false;
        }
        tokio::time::sleep(BATCH_PAUSE).await;
    }
}

/// The task of one log stream. Ends with a terminal `ended` event, unless closed first.
pub(crate) async fn run_log_channel(receiver: OsTraceRelayReceiver, sink: ChannelSink, shared: Arc<ChannelShared>) {
    let (queue, mut entries) = mpsc::channel(QUEUE_CAPACITY);
    let counters = Arc::new(Counters::default());
    let reader = ReaderTask(Some(tokio::spawn(read_logs(receiver, queue, counters.clone()))));
    if !pump(&mut entries, &counters, &sink, &shared).await {
        return;
    }
    let ended = reader.finish().await;
    // Counts that arrived after the last batch still have to be told.
    let (dropped, malformed) = counters.take();
    if (dropped > 0 || malformed > 0) && !sink.deliver(&shared, &batch_event(&[], dropped, malformed)) {
        return;
    }
    let error = ended.map(|(kind, message)| json!({"kind": kind, "message": message}));
    sink.deliver(&shared, &json!({"kind": "ended", "error": error}));
}

// ---------------------------------------------------------------------------------------------
// Backfill

/// Fetches the device's log archive since `start_time` and writes it to `destination` (through a `.part` file).
pub(crate) async fn write_archive(
    mut client: OsTraceRelayClient,
    start_time: u64,
    size_limit: u64,
    destination: &str,
    events: &EventSink,
) -> Result<ToolOutput, Failure> {
    let size_limit = size_limit.clamp(1, MAX_ARCHIVE_BYTES);
    // `size_limit` is only a request to the device; the hard ceiling is enforced here, while the archive streams
    // into its private `.part` file (nothing is held in memory beyond one device chunk).
    let hard_limit = size_limit.saturating_add(ARCHIVE_OVERSHOOT_BYTES);
    let mut partial = PartialFile::create(destination)
        .map_err(|error| ("other", format!("creating the partial file for {destination}: {error}")))?;
    let (mut writer, counter) = LimitedWriter::new(partial.take_file(), hard_limit);
    let transfer = client.create_archive(&mut writer, Some(size_limit), None, Some(start_time));
    let outcome = tokio::time::timeout(ARCHIVE_TIMEOUT, transfer).await;
    match outcome {
        Ok(Ok(())) => {}
        Ok(Err(_)) if counter.exceeded() => {
            events.issue(format!("log archive passed {hard_limit} bytes; transfer aborted"));
            return Err(limit_failure("the log archive", hard_limit));
        }
        Ok(Err(error)) => {
            events.issue(format!("log archive transfer failed: {error}"));
            return Err(failure(&error));
        }
        Err(_) => return Err(("timeout", "the log archive transfer timed out".to_string())),
    }
    let bytes = counter.written();
    let file = writer.into_inner();
    if let Err(error) = partial.commit(file) {
        events.issue(format!("log archive not moved to {destination}: {error}"));
        return Err(("other", format!("writing {destination}: {error}")));
    }
    Ok(ToolOutput::fields(json!({"archive": {"bytes": bytes}})))
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// `-1` is the whole device; otherwise one pid (filtered on the device).
fn parse_pid(pid: i64) -> Result<Option<u32>, String> {
    match pid {
        -1 => Ok(None),
        0..=0xFFFF_FFFF => Ok(Some(pid as u32)),
        _ => Err("the pid must be -1 (the whole device) or a process id".to_string()),
    }
}

/// Opens the device's live log stream, debug lines included, and delivers it to `callback` as JSON events on the
/// generation thread:
/// `{"kind":"element","value":{"entries":[{"pid","threadId","timestampMicros","level":
/// "notice|info|debug|error|fault|other","process","processPath","image","subsystem":s|null,"category":s|null,
/// "message","truncated"}],"dropped":n,"malformed":n}}` for each batch (up to 200 entries; `dropped` = entries lost
/// because the queue was full, `malformed` = packets that did not decode, both since the previous batch), and a last
/// `{"kind":"ended","error":null|{"kind":"unavailable|refused|other","message":"..."}}`. `pid` -1 streams the whole
/// device, any other value only that process (filtered on the device). Same callback, `context` and close rules as
/// `trail_idevice_generation_coredevice_stream_open`; end it with `trail_idevice_channel_close`. `*out_json` is
/// `{"ok":true,"error":null}` or an error (`kind` `rejected|unavailable|refused|timeout|unsupported|other`).
/// Returns NULL on failure. Blocks (bounded to ~25 s).
///
/// # Safety
/// `generation` null or live; `out_json` a valid pointer; `context` valid until `trail_idevice_channel_close`
/// returns, or until this call returns NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_os_trace_open(
    generation: *const TrailIDeviceGeneration,
    pid: i64,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceChannel {
    unsafe { open_os_trace(generation, pid, true, callback, context, out_json) }
}

/// `trail_idevice_generation_os_trace_open` without the debug lines, for a stream that stays open: with them every
/// process of the device sends its own, whichever `pid` the stream is for, and its log service can fall behind. A
/// process that logs waits for that service.
///
/// # Safety
/// As for `trail_idevice_generation_os_trace_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_os_trace_open_without_debug(
    generation: *const TrailIDeviceGeneration,
    pid: i64,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceChannel {
    unsafe { open_os_trace(generation, pid, false, callback, context, out_json) }
}

/// # Safety
/// As for `trail_idevice_generation_os_trace_open`.
unsafe fn open_os_trace(
    generation: *const TrailIDeviceGeneration,
    pid: i64,
    debug_lines: bool,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceChannel {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let fail = |failure: Failure| {
        write_json(out_json, error_json(&failure));
        std::ptr::null_mut()
    };
    let pid = match parse_pid(pid) {
        Ok(pid) => pid,
        Err(message) => return fail(("rejected", message)),
    };
    let Some(requests) = generation.weak_requests() else {
        return fail(("unavailable", "the generation is closed".to_string()));
    };
    let shared = Arc::new(ChannelShared::new());
    let (reply, answer) = oneshot::channel();
    let sink = ChannelSink::new(callback, context);
    let command = ToolsCommand::OpenOsTrace { pid, debug_lines, sink, shared: shared.clone(), reply };
    if let Err(failure) = submit(generation, Request::Tools(command)) {
        return fail(failure);
    }
    match answer.blocking_recv() {
        Ok(Ok(id)) => {
            write_json(out_json, ok_json(json!({})));
            Box::into_raw(Box::new(TrailIDeviceChannel::new(id, shared, requests)))
        }
        Ok(Err(failure)) => fail(failure),
        Err(_) => fail(("unavailable", "the generation thread ended".to_string())),
    }
}

/// Fetches the device's log archive of the time since `start_unix` (seconds since the unix epoch), at most
/// `size_limit` bytes (clamped to 1 byte ... 256 MiB), and writes what the device sends (a tar stream of a
/// `.logarchive`) to `dest_path` through `<dest_path>.part`. As a malloc'd JSON string (free with
/// `trail_idevice_string_free`): `{"ok":true,"archive":{"bytes":n},"error":null}` or
/// `{"ok":false,"error":{"kind":"rejected|unavailable|refused|timeout|unsupported|other","message":"..."}}`.
/// Bounded to ~140 s. `*out_json` stays NULL for a NULL handle.
///
/// # Safety
/// `generation` null or live; `dest_path` a valid C string; `out_json` a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_log_archive_write(
    generation: *const TrailIDeviceGeneration,
    start_unix: u64,
    size_limit: u64,
    dest_path: *const c_char,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let Some(destination) = unsafe { text(dest_path) }.filter(|path| !path.is_empty()) else {
        write_json(out_json, error_json(&("rejected", "the destination path is required".to_string())));
        return;
    };
    let op = ToolOp::LogArchive { start_time: start_unix, size_limit, destination: destination.to_string() };
    unsafe { *out_json = run_json(generation, op) };
}

#[cfg(test)]
pub(crate) mod tests {
    use std::sync::atomic::AtomicUsize;

    use idevice::Idevice;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    use super::*;

    fn record(message: &str) -> LogRecord {
        LogRecord {
            pid: 412,
            thread_id: 7,
            timestamp_micros: 1_764_000_000_123_456,
            level: "error",
            path: "/private/var/containers/Bundle/Application/X/Example.app/Example".into(),
            image: "Example".into(),
            subsystem: Some("com.example".into()),
            category: Some("net".into()),
            message: message.into(),
        }
    }

    #[test]
    fn a_record_becomes_json_with_the_process_name_and_nulls_for_a_missing_label() {
        let json = record_json(&record("hello"));
        assert_eq!(json["pid"], 412);
        assert_eq!(json["process"], "Example");
        assert_eq!(json["level"], "error");
        assert_eq!(json["timestampMicros"], 1_764_000_000_123_456_i64);
        assert_eq!(json["truncated"], false);
        let mut bare = record("x");
        bare.subsystem = None;
        bare.category = None;
        let json = record_json(&bare);
        assert_eq!(json["subsystem"], Json::Null);
        assert_eq!(json["category"], Json::Null);
    }

    #[test]
    fn a_long_message_is_cut_on_a_character_boundary() {
        let message = format!("a{}", "é".repeat(MAX_MESSAGE_BYTES)); // the limit falls inside a 2-byte character
        let json = record_json(&record(&message));
        assert_eq!(json["truncated"], true);
        let kept = json["message"].as_str().unwrap();
        assert!(kept.len() <= MAX_MESSAGE_BYTES);
        assert!(kept[1..].chars().all(|c| c == 'é'));
        assert_eq!(truncate_message("abc", 3), ("abc", false));
        assert_eq!(truncate_message("aéb", 2), ("a", true));
    }

    #[test]
    fn a_batch_carries_its_entries_and_the_counts() {
        let event = batch_event(&[record("a"), record("b")], 5, 1);
        assert_eq!(event["kind"], "element");
        assert_eq!(event["value"]["entries"].as_array().unwrap().len(), 2);
        assert_eq!(event["value"]["dropped"], 5);
        assert_eq!(event["value"]["malformed"], 1);
    }

    #[test]
    fn pids_are_validated() {
        assert_eq!(parse_pid(-1), Ok(None));
        assert_eq!(parse_pid(1234), Ok(Some(1234)));
        assert!(parse_pid(-2).is_err());
        assert!(parse_pid(0x1_0000_0000).is_err());
    }

    /// What the device is asked when `start` opens a stream.
    pub(crate) async fn relay_request<F>(start: impl FnOnce(OsTraceRelayClient) -> F) -> plist::Dictionary
    where
        F: Future<Output = Result<OsTraceRelayReceiver, IdeviceError>>,
    {
        let (near, mut device) = tokio::io::duplex(4096);
        let client = OsTraceRelayClient { idevice: Idevice::new(Box::new(near), "test") };
        let answered = async {
            let mut request = vec![0; device.read_u32().await.unwrap() as usize];
            device.read_exact(&mut request).await.unwrap();
            let mut answer = Vec::new();
            plist::to_writer_xml(&mut answer, &plist::Dictionary::from_iter([("Status", "RequestSuccessful")]))
                .unwrap();
            device.write_u8(1).await.unwrap();
            device.write_u32(answer.len() as u32).await.unwrap();
            device.write_all(&answer).await.unwrap();
            plist::from_bytes::<plist::Dictionary>(&request).unwrap()
        };
        let (receiver, request) = tokio::join!(start(client), answered);
        receiver.unwrap();
        request
    }

    /// With signposts on, the followed app is several times slower, and none comes out as a line.
    #[tokio::test]
    async fn the_stream_asks_the_device_for_log_lines_and_never_for_signposts() {
        let request = relay_request(|client| client.start_trace_with(Some(412), true)).await;
        assert_eq!(request["Pid"].as_signed_integer(), Some(412));
        let kinds = request["MessageFilter"].as_signed_integer().unwrap();
        assert_eq!((kinds & 0x4, kinds & 0x8), (0x4, 0));
    }

    #[tokio::test]
    async fn a_stream_without_debug_lines_asks_for_everything_else() {
        let flags = async |debug| {
            let request = relay_request(|client| client.start_trace_with(Some(412), debug)).await;
            request["StreamFlags"].as_signed_integer().unwrap()
        };
        assert_eq!((flags(true).await, flags(false).await), (0x3C, 0x1C));
    }

    #[test]
    fn a_full_queue_drops_and_counts_and_a_closed_one_stops_the_reader() {
        let counters = Counters::default();
        let (queue, entries) = mpsc::channel(2);
        assert!(enqueue(&queue, record("1"), &counters));
        assert!(enqueue(&queue, record("2"), &counters));
        assert!(enqueue(&queue, record("3"), &counters));
        assert!(enqueue(&queue, record("4"), &counters));
        assert_eq!(counters.take(), (2, 0));
        assert_eq!(counters.take(), (0, 0));
        drop(entries);
        assert!(!enqueue(&queue, record("5"), &counters));
    }

    #[tokio::test]
    async fn the_pump_batches_a_burst_and_reports_the_drops_once() {
        unsafe extern "C" fn collect(context: *mut c_void, event: *const c_char) {
            let events = unsafe { &*context.cast::<std::sync::Mutex<Vec<Json>>>() };
            let text = unsafe { std::ffi::CStr::from_ptr(event) }.to_str().unwrap();
            events.lock().unwrap().push(serde_json::from_str(text).unwrap());
        }
        let events = std::sync::Mutex::new(Vec::<Json>::new());
        let sink = ChannelSink::new(Some(collect), std::ptr::from_ref(&events).cast_mut().cast());
        let shared = ChannelShared::new();
        let counters = Counters::default();
        let (queue, mut entries) = mpsc::channel(QUEUE_CAPACITY);
        for index in 0..(MAX_BATCH + 50) {
            assert!(enqueue(&queue, record(&format!("m{index}")), &counters));
        }
        counters.dropped.store(3, Ordering::Release);
        drop(queue);
        assert!(pump(&mut entries, &counters, &sink, &shared).await);
        let events = events.lock().unwrap();
        assert_eq!(events.len(), 2);
        assert_eq!(events[0]["value"]["entries"].as_array().unwrap().len(), MAX_BATCH);
        assert_eq!(events[0]["value"]["dropped"], 3);
        assert_eq!(events[1]["value"]["entries"].as_array().unwrap().len(), 50);
        assert_eq!(events[1]["value"]["dropped"], 0);
    }

    #[tokio::test]
    async fn a_closed_channel_stops_the_pump() {
        unsafe extern "C" fn count(context: *mut c_void, _event: *const c_char) {
            unsafe { (*context.cast::<AtomicUsize>()).fetch_add(1, Ordering::SeqCst) };
        }
        let counter = AtomicUsize::new(0);
        let sink = ChannelSink::new(Some(count), std::ptr::from_ref(&counter).cast_mut().cast());
        let shared = ChannelShared::new();
        shared.close_for_test();
        let counters = Counters::default();
        let (queue, mut entries) = mpsc::channel(4);
        assert!(enqueue(&queue, record("a"), &counters));
        assert!(!pump(&mut entries, &counters, &sink, &shared).await);
        assert_eq!(counter.load(Ordering::SeqCst), 0);
    }
}
