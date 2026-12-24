//! Presence of a phone on the network, by heartbeat.
//!
//! Over Wi-Fi the phone serves CoreDeviceProxy only to a host whose heartbeat (`com.apple.mobile.heartbeat`) is
//! alive: a Marco about every 10 s that must be answered with Polo, or services are refused after ~20 s. usbmuxd does
//! this for its own Network entries; the Trail does it itself, per device while it is present (not per session).
//! Bonjour does not report a phone leaving the network in time, so this heartbeat is also the presence signal:
//! `ALIVE` once the first Marco was answered, `LOST` once when the heartbeat ends for any reason.
//!
//! One object = one heartbeat connection on its own thread and current-thread runtime. There is no internal
//! reconnect: after `LOST` the object is inert and the daemon (driven by Bonjour) closes it and opens a new one.

use std::ffi::{CStr, c_char, c_void};
use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use idevice::{HeartbeatError, IdeviceError, IdeviceService};
use idevice::services::heartbeat::HeartbeatClient;
use tokio::sync::watch;

use crate::endpoints::{DirectProvider, endpoint_get};
use crate::json_string;

/// Event codes of `TrailIDevicePresenceCallback`.
pub const PRESENCE_EVENT_ALIVE: i32 = 1;
pub const PRESENCE_EVENT_LOST: i32 = 2;

/// Whole budget to connect and receive the first Marco.
const FIRST_MARCO_BUDGET: Duration = Duration::from_secs(15);
/// Extra time past the announced interval before a missing Marco counts as lost.
const MARCO_GRACE: Duration = Duration::from_secs(5);
/// Longest `close` waits for the presence thread.
const CLOSE_JOIN_TIMEOUT: Duration = Duration::from_secs(5);
const LABEL: &str = "trail-presence";

/// Called on the presence thread with `ALIVE` (`{"interval":n}`) or `LOST` (`{"reason":"timeout|sleepy|connection|
/// refused","message":"..."}`); `json` is valid only during the call. Never called after close returns. Must not
/// block and must not call back into the presence object.
pub type TrailIDevicePresenceCallback =
    Option<unsafe extern "C" fn(context: *mut c_void, kind: i32, json: *const c_char)>;

/// Why a heartbeat ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Lost {
    Timeout,
    Sleepy,
    Connection(String),
    /// The Mac has no route to the phone right now (`EHOSTUNREACH`, `ENETUNREACH`, `ENETDOWN`): the phone left the
    /// network, or macOS blocks Trail's Local Network access (that fails at once). The daemon tells the two apart.
    Unreachable(String),
    Refused(String),
}

impl Lost {
    fn reason(&self) -> &'static str {
        match self {
            Lost::Timeout => "timeout",
            Lost::Sleepy => "sleepy",
            Lost::Connection(_) => "connection",
            Lost::Unreachable(_) => "unreachable",
            Lost::Refused(_) => "refused",
        }
    }

    fn message(&self) -> String {
        match self {
            Lost::Timeout => "no heartbeat from the device in time".to_string(),
            Lost::Sleepy => "the device is going to sleep".to_string(),
            Lost::Connection(message) | Lost::Unreachable(message) | Lost::Refused(message) => message.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Event {
    Alive { interval: u64 },
    Lost(Lost),
}

/// The heartbeat conversation, abstracted so the loop is testable without a device.
pub(crate) trait Beat {
    /// Waits up to `wait` for the next Marco; returns the interval the phone announced.
    fn marco(&mut self, wait: Duration) -> impl Future<Output = Result<u64, Lost>>;
    fn polo(&mut self) -> impl Future<Output = Result<(), Lost>>;
}

impl Beat for HeartbeatClient {
    async fn marco(&mut self, wait: Duration) -> Result<u64, Lost> {
        // `get_marco` takes whole seconds; round up so the grace is never shortened.
        let seconds = wait.as_secs() + u64::from(wait.subsec_nanos() > 0);
        self.get_marco(seconds).await.map_err(|error| match error {
            IdeviceError::Heartbeat(HeartbeatError::Timeout) => Lost::Timeout,
            IdeviceError::Heartbeat(HeartbeatError::SleepyTime) => Lost::Sleepy,
            other => socket_lost(&other),
        })
    }

    async fn polo(&mut self) -> Result<(), Lost> {
        self.send_polo().await.map_err(|error| socket_lost(&error))
    }
}

/// The heartbeat loop: first Marco (budget `first_budget`), Polo, `Alive`, then Marco/Polo with `interval + grace`
/// until something fails. Returns the single `Lost` (already emitted).
pub(crate) async fn drive<B: Beat>(beat: &mut B, first_budget: Duration, grace: Duration, emit: &impl Fn(Event)) -> Lost {
    let mut wait = first_budget;
    let mut first = true;
    loop {
        let step = async {
            let interval = beat.marco(wait).await?;
            beat.polo().await?;
            Ok::<u64, Lost>(interval)
        };
        match step.await {
            Ok(interval) => {
                if first {
                    first = false;
                    emit(Event::Alive { interval });
                }
                wait = Duration::from_secs(interval) + grace;
            }
            Err(lost) => {
                emit(Event::Lost(lost.clone()));
                return lost;
            }
        }
    }
}

/// Runs the heartbeat until it is lost or `stop` fires (then nothing more is emitted).
pub(crate) async fn run_until_stopped<B: Beat>(
    beat: &mut B,
    first_budget: Duration,
    grace: Duration,
    emit: &impl Fn(Event),
    mut stop: watch::Receiver<bool>,
) {
    tokio::select! {
        _ = drive(beat, first_budget, grace, emit) => {}
        _ = stop.wait_for(|stopped| *stopped) => {}
    }
}

/// The callback and its context. `closed` is checked and the callback run under one lock, so once `close` has taken
/// it no callback is running or will run.
struct EventSink {
    callback: TrailIDevicePresenceCallback,
    context: *mut c_void,
    closed: Mutex<bool>,
}

// SAFETY: the context is only handed back to the callback; the caller keeps it alive and thread-safe until close
// returns (documented on the C ABI).
unsafe impl Send for EventSink {}
unsafe impl Sync for EventSink {}

impl EventSink {
    fn emit(&self, event: &Event) {
        let (kind, json) = match event {
            Event::Alive { interval } => (PRESENCE_EVENT_ALIVE, format!(r#"{{"interval":{interval}}}"#)),
            Event::Lost(lost) => (
                PRESENCE_EVENT_LOST,
                format!(r#"{{"reason":"{}","message":{}}}"#, lost.reason(), json_string(&lost.message())),
            ),
        };
        let closed = self.closed.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if *closed {
            return;
        }
        if let Some(callback) = self.callback {
            let json = crate::c_string(json);
            unsafe { callback(self.context, kind, json.as_ptr()) };
        }
    }

    fn close(&self) {
        *self.closed.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = true;
    }
}

/// Opaque handle the daemon holds for one presence heartbeat.
pub struct TrailIDevicePresence {
    sink: Arc<EventSink>,
    stop: watch::Sender<bool>,
    thread: Option<std::thread::JoinHandle<()>>,
    done: std::sync::mpsc::Receiver<()>,
}

fn error_json(kind: &str, message: &str) -> String {
    format!(r#"{{"ok":false,"error":{{"kind":"{kind}","message":{}}}}}"#, json_string(message))
}

fn write_error(out: *mut *mut c_char, kind: &str, message: &str) {
    if !out.is_null() {
        unsafe { *out = crate::c_string_into_raw(error_json(kind, message)) };
    }
}

fn connect_failure(error: &IdeviceError) -> Lost {
    match error {
        IdeviceError::Socket(_) => socket_lost(error),
        other => Lost::Refused(other.to_string()),
    }
}

/// `EHOSTUNREACH`, `ENETUNREACH` and `ENETDOWN`: no route to the phone from this process (portable kinds, not
/// platform errno numbers).
const UNREACHABLE_KINDS: [std::io::ErrorKind; 3] = [
    std::io::ErrorKind::HostUnreachable,
    std::io::ErrorKind::NetworkUnreachable,
    std::io::ErrorKind::NetworkDown,
];

/// A lost connection, `Unreachable` when the socket error says there is no route (see `Lost::Unreachable`).
fn socket_lost(error: &IdeviceError) -> Lost {
    match error {
        IdeviceError::Socket(io) if UNREACHABLE_KINDS.contains(&io.kind()) => {
            Lost::Unreachable(error.to_string())
        }
        other => Lost::Connection(other.to_string()),
    }
}

async fn run_heartbeat(udid: String, sink: Arc<EventSink>, stop: watch::Receiver<bool>) {
    let emit = |event: Event| {
        if let Event::Lost(lost) = &event {
            eprintln!("presence {udid}: heartbeat lost ({}): {}", lost.reason(), lost.message());
        }
        sink.emit(&event);
    };
    // Re-read here: the daemon may have registered a new IP since `open`.
    let Some(endpoint) = endpoint_get(&udid) else {
        emit(Event::Lost(Lost::Connection("the device is not on the network".to_string())));
        return;
    };
    let provider = DirectProvider::new(endpoint, LABEL);
    let mut stop_connect = stop.clone();
    let connected = tokio::select! {
        result = tokio::time::timeout(FIRST_MARCO_BUDGET, HeartbeatClient::connect(&provider)) => result,
        _ = stop_connect.wait_for(|stopped| *stopped) => return,
    };
    let mut client = match connected {
        Ok(Ok(client)) => client,
        Ok(Err(error)) => {
            emit(Event::Lost(connect_failure(&error)));
            return;
        }
        Err(_) => {
            emit(Event::Lost(Lost::Timeout));
            return;
        }
    };
    run_until_stopped(&mut client, FIRST_MARCO_BUDGET, MARCO_GRACE, &emit, stop).await;
}

/// Opens the heartbeat of `udid` over its direct endpoint (`trail_idevice_direct_endpoint_set`) on its own thread.
/// Returns at once; the outcome arrives through `callback`: `ALIVE` after the first Marco was answered, then at most
/// one `LOST` (a failed connect or first Marco is also `LOST`, the object stays open but inert). There is no
/// internal reconnect: on `LOST`, close and open again. Returns NULL with `*out_error_json` (malloc'd, free with
/// `trail_idevice_string_free`; left NULL on success) `{"ok":false,"error":{"kind":"not_found|other","message":"..."}}`
/// when `udid` has no endpoint or the thread cannot start.
///
/// # Safety
/// `udid` must be a valid NUL-terminated C string; `out_error_json` null or valid. `context` must stay valid and be
/// thread-safe until `trail_idevice_presence_close` returns (or this call returns NULL).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_presence_open(
    udid: *const c_char,
    callback: TrailIDevicePresenceCallback,
    context: *mut c_void,
    out_error_json: *mut *mut c_char,
) -> *mut TrailIDevicePresence {
    if !out_error_json.is_null() {
        unsafe { *out_error_json = std::ptr::null_mut() };
    }
    if udid.is_null() {
        write_error(out_error_json, "other", "udid is null");
        return std::ptr::null_mut();
    }
    let Ok(udid) = unsafe { CStr::from_ptr(udid) }.to_str() else {
        write_error(out_error_json, "other", "udid is not UTF-8");
        return std::ptr::null_mut();
    };
    let udid = udid.to_string();
    if endpoint_get(&udid).is_none() {
        write_error(out_error_json, "not_found", "the device is not on the network");
        return std::ptr::null_mut();
    }

    let sink = Arc::new(EventSink { callback, context, closed: Mutex::new(false) });
    let (stop, stop_rx) = watch::channel(false);
    let (done_tx, done) = std::sync::mpsc::channel::<()>();
    let thread_sink = sink.clone();
    let thread_udid = udid.clone();
    let spawned = std::thread::Builder::new().name(format!("trail-idevice-presence-{udid}")).spawn(move || {
        match tokio::runtime::Builder::new_current_thread().enable_all().build() {
            Ok(runtime) => runtime.block_on(run_heartbeat(thread_udid, thread_sink, stop_rx)),
            Err(error) => {
                eprintln!("presence {thread_udid}: runtime failed: {error}");
                thread_sink.emit(&Event::Lost(Lost::Connection(format!("runtime: {error}"))));
            }
        }
        let _ = done_tx.send(());
    });
    match spawned {
        Ok(thread) => Box::into_raw(Box::new(TrailIDevicePresence { sink, stop, thread: Some(thread), done })),
        Err(error) => {
            write_error(out_error_json, "other", &format!("thread: {error}"));
            std::ptr::null_mut()
        }
    }
}

/// Stops the heartbeat and frees the handle; returns after the thread ended (bounded to 5 s) and no callback fires
/// after it returns. Not from the callback itself. NULL is a no-op.
///
/// # Safety
/// `presence` must be null or a handle from `trail_idevice_presence_open` not closed yet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_presence_close(presence: *mut TrailIDevicePresence) {
    if presence.is_null() {
        return;
    }
    let mut presence = unsafe { Box::from_raw(presence) };
    let _ = presence.stop.send(true);
    // Takes the sink lock: waits for a callback in flight, and none starts afterwards.
    presence.sink.close();
    match presence.done.recv_timeout(CLOSE_JOIN_TIMEOUT) {
        Ok(()) | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
            if let Some(thread) = presence.thread.take() {
                let _ = thread.join();
            }
        }
        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
            eprintln!("presence close: thread did not stop within {CLOSE_JOIN_TIMEOUT:?}, detached");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[cfg(target_os = "macos")]
    fn socket_errors_without_a_route_are_unreachable() {
        // macOS EHOSTUNREACH, ENETUNREACH, ENETDOWN (the numbers observed).
        for code in [65, 51, 50] {
            let lost = socket_lost(&IdeviceError::Socket(std::io::Error::from_raw_os_error(code)));
            assert_eq!(lost.reason(), "unreachable", "errno {code}");
            assert!(lost.message().starts_with("device socket io failed: "), "{}", lost.message());
        }
        let reset = socket_lost(&IdeviceError::Socket(std::io::Error::from_raw_os_error(54)));
        assert_eq!(reset.reason(), "connection");
        assert_eq!(socket_lost(&IdeviceError::Heartbeat(HeartbeatError::Timeout)).reason(), "connection");
    }
    use std::collections::VecDeque;
    use std::sync::Mutex as StdMutex;

    enum Step {
        Marco(u64),
        Fail(Lost),
        /// Waits out the whole `wait`, then times out (a phone that stopped talking).
        Silence,
        /// Never returns.
        Hang,
    }

    struct Fake {
        steps: VecDeque<Step>,
        polo_fails: bool,
        waits: Vec<Duration>,
    }

    impl Fake {
        fn new(steps: Vec<Step>) -> Self {
            Self { steps: steps.into(), polo_fails: false, waits: Vec::new() }
        }
    }

    impl Beat for Fake {
        async fn marco(&mut self, wait: Duration) -> Result<u64, Lost> {
            self.waits.push(wait);
            match self.steps.pop_front().unwrap_or(Step::Silence) {
                Step::Marco(interval) => Ok(interval),
                Step::Fail(lost) => Err(lost),
                Step::Silence => {
                    tokio::time::sleep(wait).await;
                    Err(Lost::Timeout)
                }
                Step::Hang => std::future::pending().await,
            }
        }

        async fn polo(&mut self) -> Result<(), Lost> {
            if self.polo_fails { Err(Lost::Connection("broken pipe".into())) } else { Ok(()) }
        }
    }

    fn collector() -> (Arc<StdMutex<Vec<Event>>>, impl Fn(Event)) {
        let events = Arc::new(StdMutex::new(Vec::new()));
        let sink = events.clone();
        (events, move |event| sink.lock().unwrap().push(event))
    }

    const FIRST: Duration = Duration::from_secs(15);
    const GRACE: Duration = Duration::from_secs(5);

    #[tokio::test(start_paused = true)]
    async fn alive_on_first_marco_then_lost_timeout_when_marco_stops() {
        let (events, emit) = collector();
        let mut fake = Fake::new(vec![Step::Marco(10), Step::Marco(10), Step::Silence]);
        let started = tokio::time::Instant::now();
        let lost = drive(&mut fake, FIRST, GRACE, &emit).await;
        assert_eq!(lost, Lost::Timeout);
        assert_eq!(*events.lock().unwrap(), vec![Event::Alive { interval: 10 }, Event::Lost(Lost::Timeout)]);
        assert_eq!(fake.waits, vec![FIRST, Duration::from_secs(15), Duration::from_secs(15)]);
        assert_eq!(started.elapsed(), Duration::from_secs(15));
    }

    #[tokio::test(start_paused = true)]
    async fn lost_sleepy_on_sleepy_time() {
        let (events, emit) = collector();
        let mut fake = Fake::new(vec![Step::Marco(10), Step::Fail(Lost::Sleepy)]);
        drive(&mut fake, FIRST, GRACE, &emit).await;
        assert_eq!(*events.lock().unwrap(), vec![Event::Alive { interval: 10 }, Event::Lost(Lost::Sleepy)]);
    }

    #[tokio::test(start_paused = true)]
    async fn lost_connection_on_read_error_and_on_polo_error() {
        let (events, emit) = collector();
        let mut fake = Fake::new(vec![Step::Marco(10), Step::Fail(Lost::Connection("reset".into()))]);
        drive(&mut fake, FIRST, GRACE, &emit).await;
        assert_eq!(
            *events.lock().unwrap(),
            vec![Event::Alive { interval: 10 }, Event::Lost(Lost::Connection("reset".into()))]
        );

        let (events, emit) = collector();
        let mut fake = Fake::new(vec![Step::Marco(10)]);
        fake.polo_fails = true;
        drive(&mut fake, FIRST, GRACE, &emit).await;
        // Polo never went out, so the phone was never reported alive.
        assert_eq!(*events.lock().unwrap(), vec![Event::Lost(Lost::Connection("broken pipe".into()))]);
    }

    #[tokio::test(start_paused = true)]
    async fn first_marco_missing_is_lost_without_alive() {
        let (events, emit) = collector();
        let mut fake = Fake::new(vec![Step::Silence]);
        drive(&mut fake, FIRST, GRACE, &emit).await;
        assert_eq!(*events.lock().unwrap(), vec![Event::Lost(Lost::Timeout)]);
    }

    #[tokio::test(start_paused = true)]
    async fn stop_before_alive_emits_nothing() {
        let (events, emit) = collector();
        let mut fake = Fake::new(vec![Step::Hang]);
        let (stop, rx) = watch::channel(false);
        let run = run_until_stopped(&mut fake, FIRST, GRACE, &emit, rx);
        let stopper = async {
            tokio::time::sleep(Duration::from_secs(1)).await;
            stop.send(true).unwrap();
        };
        tokio::join!(run, stopper);
        assert!(events.lock().unwrap().is_empty());
    }

    #[test]
    fn nothing_is_emitted_after_the_sink_is_closed() {
        use std::sync::atomic::{AtomicU32, Ordering};
        static CALLS: AtomicU32 = AtomicU32::new(0);
        unsafe extern "C" fn count(_: *mut c_void, _: i32, json: *const c_char) {
            assert!(!json.is_null());
            CALLS.fetch_add(1, Ordering::SeqCst);
        }
        let sink = EventSink { callback: Some(count), context: std::ptr::null_mut(), closed: Mutex::new(false) };
        sink.emit(&Event::Alive { interval: 10 });
        sink.close();
        sink.emit(&Event::Lost(Lost::Timeout));
        assert_eq!(CALLS.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn lost_json_is_escaped_and_open_without_endpoint_is_not_found() {
        let sink_json = format!(r#"{{"reason":"{}","message":{}}}"#, Lost::Refused("a\"b".into()).reason(), json_string("a\"b"));
        assert_eq!(sink_json, r#"{"reason":"refused","message":"a\"b"}"#);
        let udid = c"no-such-udid";
        let mut out: *mut c_char = std::ptr::null_mut();
        let handle = unsafe { trail_idevice_presence_open(udid.as_ptr(), None, std::ptr::null_mut(), &mut out) };
        assert!(handle.is_null());
        let text = unsafe { CStr::from_ptr(out) }.to_str().unwrap().to_string();
        assert!(text.contains(r#""kind":"not_found""#), "{text}");
        unsafe { crate::trail_idevice_string_free(out) };
        unsafe { trail_idevice_presence_close(std::ptr::null_mut()) };
    }
}
