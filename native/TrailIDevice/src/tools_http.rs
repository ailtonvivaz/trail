//! The HTTP requests of one process of a physical iPhone, over the generation's tunnel: the archive CFNetwork writes to
//! the system log while the instruments activity trace tap asks for it (DVT hub, which exists only with a developer
//! disk image mounted: a device without one answers `unsupported`).
//!
//! The tap names the process twice: in its target, so the device turns recording on for that process alone, and in its
//! predicate. Blocks can still hold lines of others, and `activity_tap` drops those without looking at what they say.
//!
//! Recording is a setting of the device, which renews it while the tap is alive and lets it expire a minute after. It is
//! never left to expire: closing the channel sends `stop`, waits for the device's answer and then watches that no more
//! blocks come. A recording whose connection was lost is turned off by `trail_idevice_generation_http_archive_clear_json`,
//! which starts a tap that matches nothing and stops it, because the device only turns recording off for a tap that had
//! turned it on. The setting is the device's, not the client's: a stop also ends the recording of any other tool.
//!
//! Events are `{"kind":"element","value":<the HAR entry>}`, one for each request, then the terminal `ended`.

use std::ffi::{c_char, c_void};
use std::sync::Arc;
use std::time::Duration;

use idevice::dvt::message::{AuxValue, Message};
use idevice::dvt::remote_server::{Channel, RemoteServerClient};
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use idevice::{IdeviceError, ReadWrite};
use plist::{Dictionary, Value};
use serde_json::json;
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio::time::{Instant, timeout, timeout_at};

use crate::activity_tap::{CATEGORY, SUBSYSTEM, TapDecoder};
use crate::generation::{EventSink, Failure, TrailIDeviceGeneration};
use crate::tools::{
    ChannelShared, ChannelSink, StopReply, ToolOp, ToolOutput, ToolsCommand, TrailIDeviceChannel,
    TrailIDeviceChannelCallback, failure, run_json,
};
use crate::tools_channel::{connect_service, fail_open, open_event_channel};
use crate::tools_perf::await_ready;

type Dvt = RemoteServerClient<Box<dyn ReadWrite>>;
type Tap<'a> = Channel<'a, Box<dyn ReadWrite>>;

const SERVICE: &str = "com.apple.instruments.server.services.activitytracetap";
/// Budget of turning recording on.
const START_TIMEOUT: Duration = Duration::from_secs(10);
/// Budget of the device's answer to a stop.
const STOP_TIMEOUT: Duration = Duration::from_secs(8);
/// How long no block may come after a stop, and how long to wait for that.
const QUIET: Duration = Duration::from_secs(1);
const QUIET_LIMIT: Duration = Duration::from_secs(4);
/// launchd, which makes no HTTP requests: the target of a tap that only turns recording off.
const NO_REQUESTS_PID: u32 = 1;

/// Statuses the tap sends after which no more entries come: the person stopped the recording on the device, and the
/// device could not log.
const STOPPED_ON_DEVICE: u32 = 0x8000_01F4;
const LOGGING_FAILED: u32 = 0x8000_0384;

fn config(pid: u32) -> Dictionary {
    let number = |value: i64| Value::Integer(value.into());
    Dictionary::from_iter([
        ("bm", number(0)),
        ("combineDataScope", number(0)),
        ("enableHTTPArchiveLogging", Value::Boolean(true)),
        ("machTimebaseDenom", number(3)),
        ("machTimebaseNumer", number(125)),
        ("onlySignposts", number(0)),
        ("pidToInjectCombineDYLIB", Value::String("-1".into())),
        (
            "predicate",
            Value::String(format!(
                "subsystem == '{SUBSYSTEM}' AND category == '{CATEGORY}' AND processIdentifier == {pid}"
            )),
        ),
        ("signpostsAndLogs", number(1)),
        ("targetPID", number(i64::from(pid))),
        ("trackExpiredPIDs", number(1)),
        ("trackPidToExecNameMapping", Value::Boolean(true)),
        ("ur", number(500)),
    ])
}

/// The status a control message of the tap carries, if any.
fn status(archive: &[u8]) -> Option<u32> {
    let archive = Value::from_reader(std::io::Cursor::new(archive)).ok()?;
    let objects = archive.as_dictionary()?.get("$objects")?.as_array()?;
    let object = |reference: &Value| objects.get(usize::try_from(reference.as_uid()?.get()).ok()?);
    objects.iter().find_map(|candidate| {
        let candidate = candidate.as_dictionary()?;
        let keys = candidate.get("NS.keys")?.as_array()?;
        let index = keys.iter().position(|key| object(key).and_then(Value::as_string) == Some("status"))?;
        let value = object(candidate.get("NS.objects")?.as_array()?.get(index)?)?;
        let value = value.as_unsigned_integer().or_else(|| value.as_signed_integer().map(|value| value as u64))?;
        Some(value as u32)
    })
}

/// A block of the tap; anything else it sends is a keyed archive.
fn is_block(message: &Message) -> bool {
    message.raw_data.as_ref().is_some_and(|raw| !raw.starts_with(b"bplist"))
}

async fn call(tap: &mut Tap<'_>, method: &str, budget: Duration) -> Result<(), Failure> {
    let call = tap.call_method_with_reply(Some(Value::String(method.into())), None);
    match timeout(budget, call).await {
        Ok(Ok(reply)) if reply.is_error() => Err(("refused", format!("the device refused to {method} the recording"))),
        Ok(Ok(_)) => Ok(()),
        Ok(Err(error)) => Err(failure(&error)),
        Err(_) => Err(("timeout", format!("the device did not answer the {method} of the recording"))),
    }
}

async fn start(dvt: &mut Dvt, pid: u32) -> Result<Tap<'_>, Failure> {
    let opened = timeout(START_TIMEOUT, async move {
        let mut tap = dvt.make_channel(SERVICE).await?;
        let config = AuxValue::archived_value(Value::Dictionary(config(pid)));
        tap.call_method(Some(Value::String("setConfig:".into())), Some(vec![config]), false).await?;
        Ok::<_, IdeviceError>(tap)
    });
    let mut tap = match opened.await {
        Ok(Ok(tap)) => tap,
        Ok(Err(error)) => return Err(failure(&error)),
        Err(_) => return Err(("timeout", "opening the recording timed out".to_string())),
    };
    call(&mut tap, "start", START_TIMEOUT).await?;
    Ok(tap)
}

/// Turns recording off. `Ok` only when the device answered and no block came for a while after it.
async fn stop(tap: &mut Tap<'_>) -> Result<(), Failure> {
    call(tap, "stop", STOP_TIMEOUT).await?;
    let limit = Instant::now() + QUIET_LIMIT;
    let mut quiet = Instant::now() + QUIET;
    while let Ok(message) = timeout_at(quiet, tap.read_message()).await {
        // The blocks sent before the answer are still in the queue.
        if is_block(&message.map_err(|error| failure(&error))?) {
            quiet = Instant::now() + QUIET;
        }
        if Instant::now() >= limit {
            return Err(("other", "the device kept recording after the stop".to_string()));
        }
    }
    Ok(())
}

/// Why a recording is no longer read.
enum End {
    /// The handle was closed, or freed without a close.
    Asked(Option<StopReply>),
    /// The connection is gone, and with it the way to stop.
    Lost(Failure),
    Failed(Failure),
}

async fn record(
    tap: &mut Tap<'_>,
    decoder: &mut TapDecoder,
    stops: &mut mpsc::UnboundedReceiver<StopReply>,
    sink: &ChannelSink,
    shared: &ChannelShared,
    events: EventSink,
) -> End {
    loop {
        let message = tokio::select! {
            reply = stops.recv() => return End::Asked(reply),
            message = tap.read_message() => match message {
                Ok(message) => message,
                Err(error) => return End::Lost(failure(&error)),
            },
        };
        let Some(raw) = message.raw_data.as_deref() else { continue };
        if !is_block(&message) {
            match status(raw) {
                Some(STOPPED_ON_DEVICE) => {
                    return End::Failed(("refused", "the recording was stopped on the device".to_string()));
                }
                Some(LOGGING_FAILED) => return End::Failed(("other", "the device could not record".to_string())),
                Some(status) => events.issue(format!("http archive: the tap reported {status:#x}")),
                None => {}
            }
            continue;
        }
        match decoder.read(raw) {
            Ok(entries) => {
                for entry in entries {
                    sink.deliver(shared, &json!({"kind": "element", "value": entry}));
                }
            }
            Err(unreadable) => return End::Failed(("other", format!("the recording is unreadable: {}", unreadable.0))),
        }
    }
}

async fn run(
    mut dvt: Dvt,
    pid: u32,
    mut stops: mpsc::UnboundedReceiver<StopReply>,
    sink: ChannelSink,
    shared: Arc<ChannelShared>,
    ready: oneshot::Sender<Result<(), Failure>>,
    events: EventSink,
) {
    let mut tap = match start(&mut dvt, pid).await {
        Ok(tap) => tap,
        Err(failure) => {
            let _ = ready.send(Err(failure));
            return;
        }
    };
    let _ = ready.send(Ok(()));
    let mut decoder = TapDecoder::new(pid);
    let end = record(&mut tap, &mut decoder, &mut stops, &sink, &shared, events).await;
    let counts = decoder.counts();
    events.issue(format!(
        "http archive ended: {} entries, {} lines of other processes dropped, {} incomplete",
        counts.entries, counts.other_processes, counts.broken
    ));
    let (stopped, reply) = match end {
        End::Lost((kind, message)) => {
            sink.deliver(&shared, &json!({"kind": "ended", "error": {"kind": kind, "message": message}}));
            return;
        }
        End::Asked(reply) => (stop(&mut tap).await, reply),
        End::Failed((kind, message)) => {
            // Stopped first: nobody reads the blocks anymore.
            let stopped = stop(&mut tap).await;
            sink.deliver(&shared, &json!({"kind": "ended", "error": {"kind": kind, "message": message}}));
            (stopped, stops.recv().await)
        }
    };
    if let Err(failure) = &stopped {
        events.issue(format!("stopping the http archive failed: {}", failure.1));
    }
    if let Some(reply) = reply {
        let _ = reply.send(stopped);
    }
}

/// Turns recording on for `pid` and spawns the task that reads it.
pub(crate) async fn open(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    pid: u32,
    stops: mpsc::UnboundedReceiver<StopReply>,
    sink: ChannelSink,
    shared: Arc<ChannelShared>,
) -> Result<JoinHandle<()>, Failure> {
    let dvt: Dvt = connect_service(adapter, rsd, "the instruments service").await?;
    let (ready_tx, ready_rx) = oneshot::channel();
    let task = tokio::spawn(run(dvt, pid, stops, sink, shared, ready_tx, *events));
    await_ready(ready_rx, task, "http archive").await
}

async fn clear(dvt: &mut Dvt) -> Result<(), Failure> {
    let mut tap = start(dvt, NO_REQUESTS_PID).await?;
    stop(&mut tap).await
}

/// Turns recording off when no handle is alive to do it.
pub(crate) async fn clear_once(adapter: &mut AdapterHandle, rsd: &mut RsdHandshake) -> Result<ToolOutput, Failure> {
    let mut dvt: Dvt = connect_service(adapter, rsd, "the instruments service").await?;
    clear(&mut dvt).await?;
    Ok(ToolOutput::fields(json!({})))
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Records the HTTP requests of process `pid` and delivers each one to `callback` as a HAR entry, with the event shapes
/// and the callback contract of `trail_idevice_generation_coredevice_stream_open`. `*out_json` is
/// `{"ok":true,"error":null}` or an error (`unsupported` = no developer disk image mounted; `rejected` = invalid pid).
/// Returns NULL on failure, after which the recording may still be on: end it with
/// `trail_idevice_generation_http_archive_clear_json`. Blocks (bounded to ~30 s). End it with
/// `trail_idevice_channel_close`, which answers `ok` only when the device confirmed that it stopped.
///
/// # Safety
/// As for `trail_idevice_generation_coredevice_stream_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_http_archive_open(
    generation: *const TrailIDeviceGeneration,
    pid: u32,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceChannel {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    if generation.is_null() {
        return std::ptr::null_mut();
    }
    if pid == 0 || i32::try_from(pid).is_err() {
        return fail_open(out_json, ("rejected", "the pid is not one of a process".to_string()));
    }
    let (stop, stops) = mpsc::unbounded_channel();
    let channel = unsafe {
        open_event_channel(generation, callback, context, out_json, |sink, shared, reply| {
            ToolsCommand::OpenHttpArchive { pid, stops, sink, shared, reply }
        })
    };
    if let Some(channel) = unsafe { channel.as_mut() } {
        channel.stop_with(stop);
    }
    channel
}

/// Turns HTTP recording off on the device without a handle, for one whose connection was lost:
/// `{"ok":true,"error":null}` once the device confirmed it, or an error. Blocks (bounded to ~45 s). NULL only for a NULL
/// handle. Free with `trail_idevice_string_free`.
///
/// # Safety
/// `generation` must be null or a live handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_http_archive_clear_json(
    generation: *const TrailIDeviceGeneration,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    run_json(generation, ToolOp::HttpArchiveClear)
}

#[cfg(test)]
mod tests {
    use std::ffi::CStr;
    use std::sync::Mutex;

    use serde_json::Value as Json;
    use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};

    use super::*;
    use crate::activity_tap::testing::{TapWriter, entry};

    const PID: u32 = 4_242;
    const OTHER: u32 = 731;
    const TAP_CHANNEL: i32 = 1;

    /// The device's end of the DVT connection.
    struct Device(DuplexStream);

    impl Device {
        fn connect() -> (Dvt, Self) {
            let (ours, theirs) = tokio::io::duplex(1 << 20);
            (RemoteServerClient::new(ours), Self(theirs))
        }

        async fn send(&mut self, identifier: u32, conversation: u32, channel: i32, kind: u8, payload: &[u8]) {
            let mut frame = Vec::new();
            for word in [0x1F3D_5B79, 32, 1 << 16, 16 + payload.len() as u32, identifier, conversation] {
                frame.extend_from_slice(&word.to_le_bytes());
            }
            frame.extend_from_slice(&channel.to_le_bytes());
            frame.extend_from_slice(&0u32.to_le_bytes());
            for word in [u32::from(kind), 0, payload.len() as u32, 0] {
                frame.extend_from_slice(&word.to_le_bytes());
            }
            frame.extend_from_slice(payload);
            self.0.write_all(&frame).await.unwrap();
        }

        /// What the tap pushes by itself.
        async fn push(&mut self, payload: &[u8]) {
            self.send(900, 0, -TAP_CHANNEL, 1, payload).await;
        }

        /// The next call: its identifier, its channel and its payload.
        async fn receive(&mut self) -> (u32, i32, Vec<u8>) {
            let mut header = [0u8; 32];
            self.0.read_exact(&mut header).await.unwrap();
            let word = |at: usize| u32::from_le_bytes(header[at..at + 4].try_into().unwrap());
            let mut payload = vec![0; word(12) as usize];
            self.0.read_exact(&mut payload).await.unwrap();
            (word(16), word(24) as i32, payload)
        }

        /// Answers the next call, which must be `method`, with a result or an error.
        async fn answer(&mut self, method: &str, kind: u8) -> Vec<u8> {
            let (identifier, channel, payload) = self.receive().await;
            assert!(contains(&payload, method), "expected {method}");
            self.send(identifier, 1, channel, kind, &[]).await;
            payload
        }

        /// Takes the configuration and the start of a tap.
        async fn accept(&mut self) -> Vec<u8> {
            self.answer(SERVICE, 0).await;
            let (_, _, config) = self.receive().await;
            assert!(contains(&config, "setConfig:"));
            self.answer("start", 0).await;
            config
        }
    }

    fn contains(bytes: &[u8], text: &str) -> bool {
        bytes.windows(text.len()).any(|window| window == text.as_bytes())
    }

    unsafe extern "C" fn keep(context: *mut c_void, event: *const c_char) {
        let events = unsafe { &*context.cast::<Mutex<Vec<Json>>>() };
        events.lock().unwrap().push(serde_json::from_slice(unsafe { CStr::from_ptr(event) }.to_bytes()).unwrap());
    }

    /// A recording in progress: the task, its stops and what it told. `heard` outlives the task.
    struct Recording {
        task: JoinHandle<()>,
        stops: mpsc::UnboundedSender<StopReply>,
        heard: &'static Mutex<Vec<Json>>,
        device: Device,
        config: Vec<u8>,
    }

    impl Recording {
        async fn start() -> Self {
            let (dvt, mut device) = Device::connect();
            let heard: &'static Mutex<Vec<Json>> = Box::leak(Box::default());
            let sink = ChannelSink::new(Some(keep), std::ptr::from_ref(heard).cast_mut().cast());
            let (stops, receiver) = mpsc::unbounded_channel();
            let (ready, opened) = oneshot::channel();
            let shared = Arc::new(ChannelShared::new());
            let task = tokio::spawn(run(dvt, PID, receiver, sink, shared, ready, EventSink::silent()));
            let config = device.accept().await;
            opened.await.unwrap().unwrap();
            Self { task, stops, heard, device, config }
        }

        fn stop(&self) -> oneshot::Receiver<Result<(), Failure>> {
            let (reply, answer) = oneshot::channel();
            self.stops.send(reply).unwrap();
            answer
        }

        fn events(&self) -> Vec<Json> {
            self.heard.lock().unwrap().clone()
        }
    }

    fn element(entry: &Json) -> Json {
        json!({"kind": "element", "value": entry})
    }

    #[tokio::test(start_paused = true)]
    async fn a_recording_names_its_process_drops_the_others_and_stops_when_closed() {
        let mut recording = Recording::start().await;
        for text in ["enableHTTPArchiveLogging", "targetPID", "processIdentifier == 4242"] {
            assert!(contains(&recording.config, text), "{text}");
        }
        let mut tap = TapWriter::open();
        tap.entry(OTHER, 1, &entry("private"));
        tap.entry(PID, 2, &entry("mine"));
        recording.device.push(&tap.take()).await;
        // The queue holds the block before the stop is asked.
        while recording.events().is_empty() {
            tokio::task::yield_now().await;
        }
        let answer = recording.stop();
        recording.device.answer("stop", 0).await;
        assert_eq!(answer.await.unwrap(), Ok(()));
        recording.task.await.unwrap();
        assert_eq!(recording.heard.lock().unwrap().clone(), [element(&entry("mine"))]);
    }

    #[tokio::test(start_paused = true)]
    async fn a_stop_the_device_refuses_or_ignores_is_not_confirmed() {
        let mut recording = Recording::start().await;
        let answer = recording.stop();
        recording.device.answer("stop", 4).await;
        assert_eq!(answer.await.unwrap().unwrap_err().0, "refused");

        let mut recording = Recording::start().await;
        let answer = recording.stop();
        recording.device.receive().await;
        assert_eq!(answer.await.unwrap().unwrap_err().0, "timeout");

        // It answers, and the blocks keep coming.
        let mut recording = Recording::start().await;
        let answer = recording.stop();
        recording.device.answer("stop", 0).await;
        let mut tap = TapWriter::open();
        let mut answer = std::pin::pin!(answer);
        let stopped = loop {
            tap.entry(PID, 1, &entry("late"));
            recording.device.push(&tap.take()).await;
            tokio::select! {
                stopped = &mut answer => break stopped.unwrap(),
                () = tokio::time::sleep(QUIET / 2) => {}
            }
        };
        assert_eq!(stopped.unwrap_err().0, "other");
    }

    #[tokio::test(start_paused = true)]
    async fn a_lost_connection_ends_the_recording_without_confirming_a_stop() {
        let Recording { task, stops, heard, device, .. } = Recording::start().await;
        drop(device);
        task.await.unwrap();
        let events = heard.lock().unwrap().clone();
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["kind"], "ended");
        assert_ne!(events[0]["error"], Json::Null);
        // The close of the handle finds nobody to stop the device, and says so.
        assert!(stops.send(oneshot::channel().0).is_err());
    }

    #[tokio::test(start_paused = true)]
    async fn an_unreadable_recording_is_stopped_by_itself_and_its_close_answers_that_stop() {
        let mut recording = Recording::start().await;
        recording.device.push(&[0x01]).await;
        recording.device.answer("stop", 0).await;
        assert_eq!(recording.stop().await.unwrap(), Ok(()));
        let events = recording.events();
        assert_eq!(events[0]["error"]["kind"], "other");
    }

    #[tokio::test(start_paused = true)]
    async fn clearing_starts_a_tap_that_records_nothing_and_stops_it() {
        let (mut dvt, mut device) = Device::connect();
        let (cleared, config) = tokio::join!(clear(&mut dvt), async {
            let config = device.accept().await;
            device.answer("stop", 0).await;
            // Kept open: a closed connection would not prove that nothing more came.
            tokio::time::sleep(QUIET * 2).await;
            config
        });
        assert_eq!(cleared, Ok(()));
        assert!(contains(&config, "enableHTTPArchiveLogging"));
        assert!(contains(&config, "processIdentifier == 1"));
    }

    #[test]
    fn the_status_of_a_control_message_is_read() {
        let uid = |value: u64| Value::Uid(plist::Uid::new(value));
        let message = |key: &str, value: i64| {
            let map = Dictionary::from_iter([
                ("NS.keys", Value::Array(vec![uid(2)])),
                ("NS.objects", Value::Array(vec![uid(3)])),
            ]);
            let archive = Dictionary::from_iter([(
                "$objects",
                Value::Array(vec![
                    Value::String("$null".into()),
                    Value::Dictionary(map),
                    Value::String(key.into()),
                    Value::Integer(value.into()),
                ]),
            )]);
            let mut bytes = Vec::new();
            Value::Dictionary(archive).to_writer_binary(&mut bytes).unwrap();
            bytes
        };
        assert_eq!(status(&message("status", i64::from(STOPPED_ON_DEVICE))), Some(STOPPED_ON_DEVICE));
        assert_eq!(status(&message("k", 5)), None);
        assert_eq!(status(b"bplist00"), None);
    }
}
