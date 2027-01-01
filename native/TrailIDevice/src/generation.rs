//! One session generation on a physical iPhone (I1-c): usbmuxd → lockdown → CoreDeviceProxy →
//! userspace TCP tunnel (jktcp) → RSD handshake, plus a lock-state monitor.
//!
//! Each generation owns a dedicated OS thread with a current-thread tokio runtime: the jktcp
//! adapter spawns its pump task on the runtime that creates it, so everything that touches the
//! tunnel lives on that thread. The daemon talks to it through a request channel; the lock state and
//! the tunnel liveness are atomics the daemon reads without a round trip, and every change of either
//! is pushed to the daemon through the event callback given at open (no poll on the daemon's side).
//!
//! Trail never unlocks the device: the lock monitor only reads `PasswordProtected` and
//! listens to SpringBoard's lock-state notification.

use std::ffi::{CStr, c_char, c_void};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::time::{Duration, Instant};

use idevice::IdeviceError;
use idevice::IdeviceService;
use idevice::RsdService;
use idevice::core_device_proxy::CoreDeviceProxy;
use idevice::provider::IdeviceProvider;
use idevice::rsd::RsdHandshake;
use idevice::services::lockdown::LockdownClient;
use idevice::services::notification_proxy::NotificationProxyClient;
use idevice::tcp::handle::AdapterHandle;
use tokio::sync::{mpsc, oneshot};

use crate::capture::{CaptureCommand, CaptureMsg, run_capture};
use crate::endpoints::{Transport, provider_for};
use crate::hid::{HidMsg, TouchCommand, run_hid};
use crate::media::{MediaCommand, MediaHost, MediaMsg, run_media};
use crate::remote_ax::{OpenCommand as RemoteAxOpen, RemoteAxHost};
use crate::tools::{ToolsCommand, ToolsMsg, run_tools};
use crate::{classify, json_string};

/// The largest IP packet sent to the device. The device agrees on 16000 bytes, which is what it sends, but one
/// of about 8250 bytes or more (iOS 27.3, over USB) stops the whole tunnel: no upload would ever finish.
const MAX_SENT_PACKET: u16 = 4096;
/// The IPv6 and TCP headers of a packet.
const PACKET_HEADERS: usize = 40 + 20;
/// Whole budget to bring a generation up (usbmuxd, lockdown TLS, CoreDeviceProxy, tunnel, RSD).
const OPEN_TIMEOUT: Duration = Duration::from_secs(15);
/// Budget of one functional round trip over the tunnel.
const PING_TIMEOUT: Duration = Duration::from_secs(5);
/// Extra time a `TunnelProbe` waits beyond the ping's own budget for the serve loop to answer.
const PROBE_GRACE: Duration = Duration::from_secs(1);
/// Budget of one `PasswordProtected` read by the lock monitor.
const LOCK_READ_TIMEOUT: Duration = Duration::from_secs(5);
/// How long the lock monitor waits for a notification before it re-reads anyway (a missed post),
/// and how often it retries while the lock-state notification cannot be observed. The second case
/// is temporary: every retry proves the tunnel and subscribes again.
const LOCK_POLL_INTERVAL: Duration = Duration::from_secs(10);
/// Retry interval of a lock read that failed (state unknown): the Session holds lock-gated
/// capabilities back until it is known, so it is retried sooner.
const LOCK_RETRY_INTERVAL: Duration = Duration::from_secs(2);
/// Budget of subscribing to the lock-state notification over the tunnel.
const OBSERVE_TIMEOUT: Duration = Duration::from_secs(5);

const LOCK_NOTIFICATION: &str = "com.apple.springboard.lockstate";
/// Longest the generation's close waits for the media actor to stop our stream (the stop itself is bounded
/// to 5 s; this leaves room for a queued request before it).
const MEDIA_CLOSE_TIMEOUT: Duration = Duration::from_secs(8);
/// Longest the generation's close waits for the HID actor (a touch in flight is bounded to 2 s).
const HID_CLOSE_TIMEOUT: Duration = Duration::from_secs(3);
/// Longest the generation's close waits for the tools actor (it aborts its channels when its queue closes).
const TOOLS_CLOSE_TIMEOUT: Duration = Duration::from_secs(3);
const LABEL: &str = "trail-session";

pub const LOCK_UNKNOWN: i32 = 0;
pub const LOCK_UNLOCKED: i32 = 1;
pub const LOCK_LOCKED: i32 = 2;

/// Event codes of `TrailIDeviceGenerationEventCallback`.
pub const GENERATION_EVENT_LOCK_CHANGED: i32 = 1;
pub const GENERATION_EVENT_TUNNEL_LOST: i32 = 2;
/// Something best effort failed (detail says what); for the caller's debug log, no action.
pub const GENERATION_EVENT_ISSUE: i32 = 3;

/// Called on the generation thread when the lock state changed (`1`), the tunnel was found gone
/// (`2`) or a best-effort step failed (`3`, `detail` is a NUL-terminated description valid only
/// during the call; null for the other events). Never called after `trail_idevice_generation_close`
/// returns, nor after a failed open returns. It must not block and must not call back into the
/// generation.
pub type TrailIDeviceGenerationEventCallback =
    Option<unsafe extern "C" fn(context: *mut c_void, event: i32, detail: *const c_char)>;

pub(crate) type Failure = (&'static str, String);

pub(crate) enum Request {
    Ping(oneshot::Sender<Result<u128, Failure>>),
    /// Screen stream and media-server control (I1-d), served by `MediaHost` on this thread.
    Media(MediaCommand),
    /// One touch phase on the main touchscreen (I1-e), served by the HID actor on this thread.
    Hid(TouchCommand),
    /// Device tools (apps, processes, files, generic CoreDevice calls and event channels), served by the
    /// tools actor on this thread.
    Tools(ToolsCommand),
    /// One raw byte channel to the remote AX service (X-1), served by `RemoteAxHost` on this thread.
    RemoteAx(RemoteAxOpen),
    /// A screenshot, served by the capture actor on this thread (its own service client, kept open).
    Capture(CaptureCommand),
}

/// The callback and its context, moved to the generation thread. The context is the caller's: it stays
/// valid until close returns, which joins that thread.
#[derive(Clone, Copy)]
pub(crate) struct EventSink {
    callback: TrailIDeviceGenerationEventCallback,
    context: *mut c_void,
}

// SAFETY: the context is only handed back to the callback; the caller keeps it alive and
// thread-safe for the generation's lifetime (documented on the C ABI).
unsafe impl Send for EventSink {}
unsafe impl Sync for EventSink {}

impl EventSink {
    #[cfg(test)]
    pub(crate) fn silent() -> Self {
        Self { callback: None, context: std::ptr::null_mut() }
    }

    fn emit(&self, event: i32) {
        if let Some(callback) = self.callback {
            unsafe { callback(self.context, event, std::ptr::null()) };
        }
    }

    pub(crate) fn issue(&self, detail: String) {
        if let Some(callback) = self.callback {
            let detail = crate::c_string(detail);
            unsafe { callback(self.context, GENERATION_EVENT_ISSUE, detail.as_ptr()) };
        }
    }
}

/// Opaque handle the daemon holds for one generation.
pub struct TrailIDeviceGeneration {
    requests: Option<mpsc::UnboundedSender<Request>>,
    thread: Option<std::thread::JoinHandle<()>>,
    lock_state: Arc<AtomicI32>,
    alive: Arc<AtomicBool>,
}

struct Opened {
    transport: &'static str,
    rsd_port: u16,
    services: Vec<String>,
}

struct Live {
    adapter: AdapterHandle,
    rsd_port: u16,
}

/// Opens a generation to `udid` over `transport` (0 = USB, 1 = network). Blocks until the RSD
/// handshake finished or failed (bounded). Writes a malloc'd JSON answer to `out_json` (free it
/// with `trail_idevice_string_free`):
/// `{"ok":true,"info":{"transport":"usb|network","rsdPort":n,"services":[...],"lock":"locked|unlocked|unknown"},"error":null}`
/// or `{"ok":false,"info":null,"error":{"kind":"untrusted|locked|not_found|unavailable|other","message":"..."}}`.
/// Returns the handle on success, null on failure (or invalid arguments, with `out_json` left null).
///
/// # Safety
/// `udid` must be a valid NUL-terminated C string; `out_json` must be a valid pointer. `context`
/// must stay valid, and be safe to use from another thread, until close returns (or this call
/// returns null).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_open(
    udid: *const c_char,
    transport: u32,
    callback: TrailIDeviceGenerationEventCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceGeneration {
    if udid.is_null() || out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Ok(udid) = unsafe { CStr::from_ptr(udid) }.to_str() else {
        return std::ptr::null_mut();
    };
    let udid = udid.to_string();
    let want_usb = Transport::from_abi(transport) == Transport::Usb;
    let events = EventSink { callback, context };

    let lock_state = Arc::new(AtomicI32::new(LOCK_UNKNOWN));
    let alive = Arc::new(AtomicBool::new(false));
    let (requests, rx) = mpsc::unbounded_channel::<Request>();
    let (opened_tx, opened_rx) = std::sync::mpsc::channel::<Result<Opened, Failure>>();

    let thread_lock = lock_state.clone();
    let thread_alive = alive.clone();
    let spawned = std::thread::Builder::new()
        .name(format!("trail-idevice-generation-{udid}"))
        .spawn(move || {
            let runtime = match tokio::runtime::Builder::new_current_thread().enable_all().build() {
                Ok(runtime) => runtime,
                Err(error) => {
                    let _ = opened_tx.send(Err(("other", format!("runtime: {error}"))));
                    return;
                }
            };
            let generation = Generation { lock_state: thread_lock, alive: thread_alive, events };
            runtime.block_on(generation.serve(udid, want_usb, rx, opened_tx));
        });
    let thread = match spawned {
        Ok(thread) => thread,
        Err(error) => {
            write_json(out_json, failure_json(&("other", format!("thread: {error}"))));
            return std::ptr::null_mut();
        }
    };

    match opened_rx.recv() {
        Ok(Ok(opened)) => {
            let services = opened
                .services
                .iter()
                .map(|name| json_string(name))
                .collect::<Vec<_>>()
                .join(",");
            let lock = lock_name(lock_state.load(Ordering::Acquire));
            write_json(
                out_json,
                format!(
                    r#"{{"ok":true,"info":{{"transport":"{}","rsdPort":{},"services":[{services}],"lock":"{lock}"}},"error":null}}"#,
                    opened.transport, opened.rsd_port
                ),
            );
            Box::into_raw(Box::new(TrailIDeviceGeneration {
                requests: Some(requests),
                thread: Some(thread),
                lock_state,
                alive,
            }))
        }
        Ok(Err(failure)) => {
            drop(requests);
            let _ = thread.join();
            write_json(out_json, failure_json(&failure));
            std::ptr::null_mut()
        }
        Err(_) => {
            drop(requests);
            let _ = thread.join();
            write_json(out_json, failure_json(&("other", "generation thread ended".to_string())));
            std::ptr::null_mut()
        }
    }
}

/// Functional round trip over the tunnel: opens and closes a TCP connection to the RSD port.
/// Blocks (bounded to 5 s). Returns a malloc'd JSON answer:
/// `{"ok":true,"elapsedMs":n,"error":null}` or `{"ok":false,"elapsedMs":null,"error":{"kind","message"}}`.
/// Null only for a null handle.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_ping_json(
    generation: *const TrailIDeviceGeneration,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let answer = ping(generation);
    let json = match answer {
        Ok(elapsed) => format!(r#"{{"ok":true,"elapsedMs":{elapsed},"error":null}}"#),
        Err(failure) => {
            format!(
                r#"{{"ok":false,"elapsedMs":null,"error":{{"kind":"{}","message":{}}}}}"#,
                failure.0,
                json_string(&failure.1)
            )
        }
    };
    crate::c_string_into_raw(json)
}

/// Lock state the generation knows now, without a device round trip: 0 unknown, 1 unlocked,
/// 2 locked. 0 for a null handle.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_lock_state(generation: *const TrailIDeviceGeneration) -> i32 {
    unsafe { generation.as_ref() }.map_or(LOCK_UNKNOWN, |generation| generation.lock_state.load(Ordering::Acquire))
}

/// Whether the generation's tunnel is still up as far as the library knows (no round trip has
/// failed). A `true` is not readiness: `trail_idevice_generation_ping_json` is the functional check.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_is_alive(generation: *const TrailIDeviceGeneration) -> bool {
    unsafe { generation.as_ref() }.is_some_and(|generation| generation.alive.load(Ordering::Acquire))
}

/// Closes the tunnel and joins the generation thread; no event fires after it returns. Null is a
/// no-op.
///
/// # Safety
/// `generation` must be null or a handle from `trail_idevice_generation_open` not closed yet.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_close(generation: *mut TrailIDeviceGeneration) {
    if generation.is_null() {
        return;
    }
    let mut generation = unsafe { Box::from_raw(generation) };
    // Dropping the sender ends the serve loop, which closes the tunnel.
    drop(generation.requests.take());
    if let Some(thread) = generation.thread.take() {
        let _ = thread.join();
    }
}

fn ping(generation: &TrailIDeviceGeneration) -> Result<u128, Failure> {
    if !generation.alive.load(Ordering::Acquire) {
        return Err(("unavailable", "the tunnel to the device is closed".to_string()));
    }
    let requests = generation
        .requests
        .as_ref()
        .ok_or_else(|| ("unavailable", "the generation is closed".to_string()))?;
    let (reply, answer) = oneshot::channel();
    requests
        .send(Request::Ping(reply))
        .map_err(|_| ("unavailable", "the generation thread ended".to_string()))?;
    answer
        .blocking_recv()
        .map_err(|_| ("unavailable", "the generation thread ended".to_string()))?
}

/// Queues `request` for the generation thread. An ended thread or a closed generation is `unavailable`.
pub(crate) fn submit(generation: &TrailIDeviceGeneration, request: Request) -> Result<(), Failure> {
    generation
        .requests
        .as_ref()
        .ok_or_else(|| ("unavailable", "the generation is closed".to_string()))?
        .send(request)
        .map_err(|_| ("unavailable", "the generation thread ended".to_string()))
}

impl TrailIDeviceGeneration {
    /// A sender that does not keep the generation thread alive: a stream handle outliving its
    /// generation must not stop `trail_idevice_generation_close` from ending the serve loop.
    pub(crate) fn weak_requests(&self) -> Option<mpsc::WeakUnboundedSender<Request>> {
        self.requests.as_ref().map(mpsc::UnboundedSender::downgrade)
    }
}

fn write_json(out: *mut *mut c_char, json: String) {
    unsafe { *out = crate::c_string_into_raw(json) };
}

fn failure_json(failure: &Failure) -> String {
    format!(
        r#"{{"ok":false,"info":null,"error":{{"kind":"{}","message":{}}}}}"#,
        failure.0,
        json_string(&failure.1)
    )
}

fn lock_name(state: i32) -> &'static str {
    match state {
        LOCK_UNLOCKED => "unlocked",
        LOCK_LOCKED => "locked",
        _ => "unknown",
    }
}

/// What the lock monitor (and the actors, through `TunnelProbe`) tell the serve loop.
pub(crate) enum MonitorSignal {
    /// Prove the tunnel with a round trip. From the lock monitor (`None`): the lock-state notification is not
    /// observed, so when the tunnel holds, subscribe again. From an actor (`Some`): it dropped a service link on
    /// a timeout or I/O error and asks whether the generation's tunnel is still alive; the answer goes back on
    /// the channel and nothing is subscribed.
    CheckTunnel(Option<oneshot::Sender<Tunnel>>),
}

/// Whether the generation's tunnel survived a failed call: `Alive` keeps the failure contained to the
/// call; `Lost` means the generation is gone and the daemon retires the Session.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Tunnel {
    Alive,
    Lost,
}

impl Tunnel {
    /// The value of the `tunnel` field of a failure's JSON.
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Tunnel::Alive => "alive",
            Tunnel::Lost => "lost",
        }
    }
}

/// How an actor asks the serve loop to prove the tunnel after dropping a link. Cloneable and owned by the
/// actor; the serve loop answers from its own future, so a probe never blocks the other actors.
#[derive(Clone)]
pub(crate) struct TunnelProbe {
    signals: mpsc::UnboundedSender<MonitorSignal>,
    alive: Arc<AtomicBool>,
}

impl TunnelProbe {
    /// Round trip over the tunnel, bounded to `PING_TIMEOUT` plus a small grace for the serve loop to answer. A
    /// tunnel already marked gone, a serve loop that ended, or no answer in time is `Lost`: the probe's own ping
    /// is bounded to `PING_TIMEOUT`, so a missing answer means the generation is not serving.
    pub(crate) async fn check(&self) -> Tunnel {
        if !self.alive.load(Ordering::Acquire) {
            return Tunnel::Lost;
        }
        let (reply, answer) = oneshot::channel();
        if self.signals.send(MonitorSignal::CheckTunnel(Some(reply))).is_err() {
            return Tunnel::Lost;
        }
        match tokio::time::timeout(PING_TIMEOUT + PROBE_GRACE, answer).await {
            Ok(Ok(tunnel)) => tunnel,
            Ok(Err(_)) | Err(_) => Tunnel::Lost,
        }
    }
}

type BoxFuture<T> = Pin<Box<dyn Future<Output = T>>>;

/// Who waits for the tunnel check in flight.
#[derive(Default)]
struct CheckWaiters {
    /// The daemon pings (`Request::Ping`): they want the round trip's milliseconds.
    pings: Vec<oneshot::Sender<Result<u128, Failure>>>,
    /// Actors' probes (`MonitorSignal::CheckTunnel(Some(_))`): they want alive or lost.
    probes: Vec<oneshot::Sender<Tunnel>>,
    /// The lock monitor asked (`CheckTunnel(None)`): when the tunnel holds, subscribe again.
    monitor: bool,
}

/// One party that asks for a tunnel check.
enum CheckWaiter {
    Ping(oneshot::Sender<Result<u128, Failure>>),
    Signal(Option<oneshot::Sender<Tunnel>>),
}

/// The tunnel check (a round trip with a 5 s budget) as a future the serve loop polls beside the actors, never
/// awaited inside one of its branches: a check that hangs on a slow device must not stop the HID, tools and media
/// actors from being polled (a touch in flight has a 2 s budget). One check runs at a time; whoever asks while it
/// runs joins it and gets its answer when it ends. The check owns clones of the tunnel handle, so dropping this
/// value (the generation closing) cancels it and drops the waiters' senders: no task outlives the generation.
struct TunnelChecks {
    in_flight: Option<BoxFuture<Result<u128, Failure>>>,
    waiters: CheckWaiters,
}

/// What a finished check says, with the waiters to answer.
struct FinishedCheck {
    result: Result<u128, Failure>,
    waiters: CheckWaiters,
}

/// What the serve loop does after answering a finished check.
#[derive(Debug, PartialEq, Eq)]
struct CheckOutcome {
    /// The tunnel is gone.
    lost: bool,
    /// The lock monitor asked and the tunnel holds: subscribe to the lock notification again.
    resubscribe: bool,
    /// The cause to log when the failed check was one of the monitor's or an actor's (a caller's ping gets it as
    /// its own answer).
    failure_detail: Option<String>,
}

impl TunnelChecks {
    fn new() -> Self {
        Self { in_flight: None, waiters: CheckWaiters::default() }
    }

    fn is_running(&self) -> bool {
        self.in_flight.is_some()
    }

    /// Adds `waiter`; `start` builds the check only when none is running (coalescing).
    fn join(&mut self, waiter: CheckWaiter, start: impl FnOnce() -> BoxFuture<Result<u128, Failure>>) {
        match waiter {
            CheckWaiter::Ping(reply) => self.waiters.pings.push(reply),
            CheckWaiter::Signal(Some(reply)) => self.waiters.probes.push(reply),
            CheckWaiter::Signal(None) => self.waiters.monitor = true,
        }
        if self.in_flight.is_none() {
            self.in_flight = Some(start());
        }
    }

    /// Resolves when the running check ends (never while none runs: guard the select branch with
    /// `is_running`). Cancel-safe: dropped half way, the check stays in place and is polled again.
    async fn finished(&mut self) -> FinishedCheck {
        let result = match self.in_flight.as_mut() {
            Some(check) => check.await,
            None => std::future::pending().await,
        };
        self.in_flight = None;
        FinishedCheck { result, waiters: std::mem::take(&mut self.waiters) }
    }
}

impl FinishedCheck {
    /// Answers every waiter with the result.
    fn answer(self) -> CheckOutcome {
        let FinishedCheck { result, waiters } = self;
        let CheckWaiters { pings, probes, monitor } = waiters;
        let not_swift_only = monitor || !probes.is_empty();
        match result {
            Ok(elapsed) => {
                for reply in pings {
                    let _ = reply.send(Ok(elapsed));
                }
                for reply in probes {
                    // An actor's probe only needs the answer; the lock subscription is the monitor's business.
                    let _ = reply.send(Tunnel::Alive);
                }
                CheckOutcome { lost: false, resubscribe: monitor, failure_detail: None }
            }
            Err(failure) => {
                let detail = failure.1.clone();
                for reply in pings {
                    let _ = reply.send(Err(failure.clone()));
                }
                for reply in probes {
                    let _ = reply.send(Tunnel::Lost);
                }
                CheckOutcome { lost: true, resubscribe: false, failure_detail: not_swift_only.then_some(detail) }
            }
        }
    }
}

/// Resolves with the future in `slot` once it completes, then empties the slot; never while the slot is empty
/// (guard the select branch with `is_some`). Cancel-safe.
async fn drive<T>(slot: &mut Option<BoxFuture<T>>) -> T {
    let output = match slot.as_mut() {
        Some(future) => future.await,
        None => std::future::pending().await,
    };
    *slot = None;
    output
}

/// A round trip over the tunnel, on its own clone of the handle.
fn start_check(adapter: &AdapterHandle, rsd_port: u16) -> BoxFuture<Result<u128, Failure>> {
    Box::pin(ping_tunnel(adapter.clone(), rsd_port))
}

/// A subscription to the lock notification, on its own clones of the tunnel handles.
fn start_observe(adapter: &AdapterHandle, handshake: &RsdHandshake) -> BoxFuture<Result<NotificationProxyClient, String>> {
    let (mut adapter, mut handshake) = (adapter.clone(), handshake.clone());
    Box::pin(async move { observe_lock(&mut adapter, &mut handshake).await })
}

/// State shared by the generation thread's tasks.
struct Generation {
    lock_state: Arc<AtomicI32>,
    alive: Arc<AtomicBool>,
    events: EventSink,
}

impl Generation {
    async fn serve(
        self,
        udid: String,
        want_usb: bool,
        mut requests: mpsc::UnboundedReceiver<Request>,
        opened: std::sync::mpsc::Sender<Result<Opened, Failure>>,
    ) {
        // One budget for the whole bring-up, the first lock read and the subscription included.
        let bring_up = async {
            let (mut live, mut handshake, provider) = connect(&udid, want_usb).await?;
            let first_lock = read_password_protected(&*provider).await;
            let notifications = observe_lock(&mut live.adapter, &mut handshake).await;
            Ok::<_, Failure>((live, handshake, provider, first_lock, notifications))
        };
        let brought_up = match tokio::time::timeout(OPEN_TIMEOUT, bring_up).await {
            Ok(result) => result,
            Err(_) => Err(("unavailable", "opening the session timed out".to_string())),
        };
        let (mut live, handshake, provider, first_lock, notifications) = match brought_up {
            Ok(parts) => parts,
            Err(failure) => {
                let _ = opened.send(Err(failure));
                return;
            }
        };
        self.alive.store(true, Ordering::Release);
        match first_lock {
            Ok(locked) => self.lock_state.store(lock_code(locked), Ordering::Release),
            Err(cause) => self.events.issue(format!("first lock read failed: {cause}")),
        }
        let notifications = match notifications {
            Ok(client) => Some(client),
            Err(cause) => {
                self.events.issue(format!("lock notification not observed: {cause}"));
                None
            }
        };

        // Media control (display-service XPC, stops that wait seconds) runs as its own future beside this
        // loop, so a slow media request never starves the lock monitor, the tunnel check or pings.
        let (signals, mut signal_rx) = mpsc::unbounded_channel::<MonitorSignal>();
        let probe = TunnelProbe { signals: signals.clone(), alive: self.alive.clone() };
        let (media_tx, media_rx) = mpsc::unbounded_channel::<MediaMsg>();
        let media_actor = run_media(
            MediaHost::new(live.adapter.clone(), handshake.clone(), probe.clone()),
            media_rx,
            self.events,
        );
        tokio::pin!(media_actor);
        let mut media_done = false;
        // Touch input (universalhidservice) is its own future too, for the same reason; no media session.
        let (hid_tx, hid_rx) = mpsc::unbounded_channel::<HidMsg>();
        let hid_actor = run_hid(live.adapter.clone(), handshake.clone(), hid_rx, self.events, probe.clone());
        tokio::pin!(hid_actor);
        let mut hid_done = false;
        // Apps, processes, files and generic CoreDevice calls: its own future as well (an uninstall or a pull
        // waits seconds), with its event channels as tasks on this runtime.
        let (tools_tx, tools_rx) = mpsc::unbounded_channel::<ToolsMsg>();
        let tools_actor = run_tools(live.adapter.clone(), handshake.clone(), tools_rx, self.events, probe.clone());
        tokio::pin!(tools_actor);
        let mut tools_done = false;
        // Screenshots: their own future with a service client kept open (a capture waits up to a second and the
        // device takes one at a time), so a capture never holds the media or touch actors.
        let (capture_tx, capture_rx) = mpsc::unbounded_channel::<CaptureMsg>();
        let capture_actor = run_capture(live.adapter.clone(), handshake.clone(), capture_rx, self.events, probe.clone());
        tokio::pin!(capture_actor);
        let mut capture_done = false;
        let mut remote_ax = RemoteAxHost::new(live.adapter.clone(), handshake.clone(), self.events);
        let mut services: Vec<String> = handshake.services.keys().cloned().collect();
        services.sort();
        let _ = opened.send(Ok(Opened {
            transport: if want_usb { "usb" } else { "network" },
            rsd_port: live.rsd_port,
            services,
        }));

        let (proxies, proxy_rx) = mpsc::unbounded_channel::<NotificationProxyClient>();
        // The lock monitor never ends on its own; it runs beside the request loop on this thread
        // until the tunnel is found gone or the generation is closed.
        let monitor = lock_monitor(provider, notifications, &self.lock_state, self.events, signals, proxy_rx);
        tokio::pin!(monitor);
        // Nothing the device may be slow to answer is awaited inside a branch below: the tunnel check and the
        // lock subscription are futures of this select (see `TunnelChecks`), so the actors keep being polled.
        let mut checks = TunnelChecks::new();
        let mut subscription: Option<BoxFuture<Result<NotificationProxyClient, String>>> = None;
        loop {
            tokio::select! {
                request = requests.recv() => match request {
                    Some(Request::Ping(reply)) => {
                        checks.join(CheckWaiter::Ping(reply), || start_check(&live.adapter, live.rsd_port));
                    }
                    Some(Request::Media(command)) => {
                        let _ = media_tx.send(MediaMsg::Command(command));
                    }
                    Some(Request::Hid(command)) => {
                        let _ = hid_tx.send(HidMsg::Touch(command));
                    }
                    Some(Request::Tools(command)) => {
                        let _ = tools_tx.send(ToolsMsg::Command(command));
                    }
                    Some(Request::RemoteAx(command)) => remote_ax.open(command),
                    Some(Request::Capture(command)) => {
                        let _ = capture_tx.send(CaptureMsg::Command(command));
                    }
                    None => {
                        self.alive.store(false, Ordering::Release);
                        // A check or subscription in flight is cancelled; its waiters see the generation end.
                        drop(checks);
                        drop(subscription);
                        // Our own stream first (its stop needs the tunnel), then the tunnel. The actor
                        // stops it once its channel closes; bounded so a hung device cannot hold the close.
                        drop(media_tx);
                        drop(hid_tx);
                        drop(tools_tx);
                        drop(capture_tx);
                        if !media_done
                            && tokio::time::timeout(MEDIA_CLOSE_TIMEOUT, &mut media_actor).await.is_err()
                        {
                            self.events.issue("media control did not finish at close".to_string());
                        }
                        if !tools_done {
                            // Ends its event channels: no callback of theirs runs after the close returns.
                            let _ = tokio::time::timeout(TOOLS_CLOSE_TIMEOUT, &mut tools_actor).await;
                        }
                        if !hid_done {
                            // Idle at close: it ends as soon as its channel is closed; a send in flight is bounded.
                            let _ = tokio::time::timeout(HID_CLOSE_TIMEOUT, &mut hid_actor).await;
                        }
                        if !capture_done {
                            // A capture in flight is bounded too; the kept client goes with the actor.
                            let _ = tokio::time::timeout(HID_CLOSE_TIMEOUT, &mut capture_actor).await;
                        }
                        // Channels first: no callback of theirs runs once the tunnel goes.
                        drop(remote_ax);
                        let _ = live.adapter.close().await;
                        return;
                    }
                },
                Some(MonitorSignal::CheckTunnel(reply)) = signal_rx.recv() => {
                    checks.join(CheckWaiter::Signal(reply), || start_check(&live.adapter, live.rsd_port));
                }
                finished = checks.finished(), if checks.is_running() => {
                    let outcome = finished.answer();
                    if let Some(detail) = outcome.failure_detail {
                        self.events.issue(format!("tunnel check failed: {detail}"));
                    }
                    if outcome.lost {
                        self.tunnel_lost();
                        break;
                    }
                    if outcome.resubscribe && subscription.is_none() {
                        subscription = Some(start_observe(&live.adapter, &handshake));
                    }
                }
                subscribed = drive(&mut subscription), if subscription.is_some() => match subscribed {
                    Ok(client) => {
                        let _ = proxies.send(client);
                    }
                    Err(cause) => self.events.issue(format!("lock notification still not observed: {cause}")),
                },
                () = &mut monitor => {}
                () = &mut media_actor, if !media_done => { media_done = true; }
                () = &mut hid_actor, if !hid_done => { hid_done = true; }
                () = &mut tools_actor, if !tools_done => { tools_done = true; }
                () = &mut capture_actor, if !capture_done => { capture_done = true; }
            }
        }
        // The tunnel is gone: nothing left to monitor. Answer until the daemon closes the generation.
        drop(checks);
        drop(subscription);
        let _ = live.adapter.close().await;
        let _ = media_tx.send(MediaMsg::TunnelLost);
        let _ = hid_tx.send(HidMsg::TunnelLost);
        let _ = tools_tx.send(ToolsMsg::TunnelLost);
        let _ = capture_tx.send(CaptureMsg::TunnelLost);
        loop {
            tokio::select! {
                request = requests.recv() => match request {
                    Some(Request::Ping(reply)) => {
                        let _ = reply.send(Err(("unavailable", "the tunnel to the device is closed".to_string())));
                    }
                    Some(Request::Media(command)) => {
                        let _ = media_tx.send(MediaMsg::Command(command));
                    }
                    Some(Request::Hid(command)) => {
                        let _ = hid_tx.send(HidMsg::Touch(command));
                    }
                    Some(Request::Tools(command)) => {
                        let _ = tools_tx.send(ToolsMsg::Command(command));
                    }
                    Some(Request::RemoteAx(command)) => {
                        command.refuse(("unavailable", "the tunnel to the device is closed".to_string()));
                    }
                    Some(Request::Capture(command)) => {
                        let _ = capture_tx.send(CaptureMsg::Command(command));
                    }
                    None => break,
                },
                () = &mut media_actor, if !media_done => { media_done = true; }
                () = &mut hid_actor, if !hid_done => { hid_done = true; }
                () = &mut tools_actor, if !tools_done => { tools_done = true; }
                () = &mut capture_actor, if !capture_done => { capture_done = true; }
            }
        }
        // Closing: the actor aborts what is left of the stream (the tunnel is gone, nothing to stop).
        drop(media_tx);
        drop(hid_tx);
        drop(tools_tx);
        drop(capture_tx);
        if !media_done {
            let _ = tokio::time::timeout(MEDIA_CLOSE_TIMEOUT, &mut media_actor).await;
        }
        if !capture_done {
            let _ = tokio::time::timeout(HID_CLOSE_TIMEOUT, &mut capture_actor).await;
        }
        if !hid_done {
            let _ = tokio::time::timeout(HID_CLOSE_TIMEOUT, &mut hid_actor).await;
        }
        if !tools_done {
            let _ = tokio::time::timeout(TOOLS_CLOSE_TIMEOUT, &mut tools_actor).await;
        }
    }

    fn tunnel_lost(&self) {
        if self.alive.swap(false, Ordering::AcqRel) {
            self.events.emit(GENERATION_EVENT_TUNNEL_LOST);
        }
    }
}

fn lock_code(locked: bool) -> i32 {
    if locked { LOCK_LOCKED } else { LOCK_UNLOCKED }
}

/// Subscribes to SpringBoard's lock-state notification over the tunnel (bounded).
async fn observe_lock(
    adapter: &mut AdapterHandle,
    handshake: &mut RsdHandshake,
) -> Result<NotificationProxyClient, String> {
    let observe = async {
        let mut client = NotificationProxyClient::connect_rsd(adapter, handshake)
            .await
            .map_err(|error| format!("notification proxy: {error}"))?;
        client
            .observe_notification(LOCK_NOTIFICATION)
            .await
            .map_err(|error| format!("observe: {error}"))?;
        Ok(client)
    };
    tokio::time::timeout(OBSERVE_TIMEOUT, observe)
        .await
        .unwrap_or_else(|_| Err("timed out".to_string()))
}

async fn connect(udid: &str, want_usb: bool) -> Result<(Live, RsdHandshake, Box<dyn IdeviceProvider>), Failure> {
    let transport = if want_usb { Transport::Usb } else { Transport::Network };
    let provider = provider_for(udid, transport, LABEL).await?;
    tunnel_up(provider).await
}

/// The largest TCP payload to send in one packet of a tunnel whose handshake agreed on `mtu`.
fn sent_segment_size(mtu: u16) -> usize {
    usize::from(mtu.min(MAX_SENT_PACKET)).saturating_sub(PACKET_HEADERS)
}

async fn tunnel_up(provider: Box<dyn IdeviceProvider>) -> Result<(Live, RsdHandshake, Box<dyn IdeviceProvider>), Failure> {
    // No pairing record means the device does not trust this Mac (never did, or the trust was cleared).
    // Asked here because the proxy below fails on it with a generic error, which would read as a
    // transient failure worth retrying instead of "tap Trust".
    provider
        .get_pairing_file()
        .await
        .map_err(|error| ("untrusted", format!("no pairing record: {error}")))?;

    let proxy = CoreDeviceProxy::connect(&*provider).await.map_err(|error| classify(&error))?;
    let rsd_port = proxy.tunnel_info().server_rsd_port;
    let segment = sent_segment_size(proxy.tunnel_info().mtu);
    let mut tunnel = proxy.create_software_tunnel().map_err(|error| classify(&error))?;
    tunnel.set_mss(segment);
    let mut adapter = tunnel.to_async_handle();
    let rsd = adapter
        .connect(rsd_port)
        .await
        .map_err(|error| ("unavailable", format!("RSD connect: {error}")))?;
    let handshake = RsdHandshake::new(rsd).await.map_err(|error| classify(&error))?;
    Ok((Live { adapter, rsd_port }, handshake, provider))
}

async fn ping_tunnel(mut adapter: AdapterHandle, rsd_port: u16) -> Result<u128, Failure> {
    let started = Instant::now();
    match tokio::time::timeout(PING_TIMEOUT, adapter.connect(rsd_port)).await {
        Ok(Ok(mut stream)) => {
            stream.close();
            Ok(started.elapsed().as_millis())
        }
        Ok(Err(error)) => Err(("unavailable", format!("tunnel round trip failed: {error}"))),
        Err(_) => Err(("unavailable", "tunnel round trip timed out".to_string())),
    }
}

async fn read_password_protected(provider: &dyn IdeviceProvider) -> Result<bool, String> {
    let read = async {
        let pairing = provider
            .get_pairing_file()
            .await
            .map_err(|error| format!("pairing record: {error}"))?;
        let mut lockdown = LockdownClient::connect(provider)
            .await
            .map_err(|error| format!("lockdown connect: {error}"))?;
        lockdown
            .start_session(&pairing)
            .await
            .map_err(|error| format!("lockdown session: {error}"))?;
        let value = lockdown
            .get_value(Some("PasswordProtected"), None)
            .await
            .map_err(|error| format!("PasswordProtected: {error}"))?
            .as_boolean()
            .ok_or_else(|| "PasswordProtected is not a boolean".to_string());
        // Best effort: the connection is dropped right after either way.
        let _ = lockdown.stop_session().await;
        value
    };
    tokio::time::timeout(LOCK_READ_TIMEOUT, read)
        .await
        .unwrap_or_else(|_| Err("timed out".to_string()))
}

/// Re-reads `PasswordProtected` on every SpringBoard lock-state notification and emits
/// `GENERATION_EVENT_LOCK_CHANGED` when the value moved. Without the notification (it could not
/// be observed, or its proxy failed) it asks the serve loop to prove the tunnel and subscribe
/// again on every `LOCK_POLL_INTERVAL`, re-reading meanwhile; a new subscription arrives on
/// `proxies`. While the state is unknown (a read failed), it retries every `LOCK_RETRY_INTERVAL`.
async fn lock_monitor(
    provider: Box<dyn IdeviceProvider>,
    mut notifications: Option<NotificationProxyClient>,
    lock_state: &AtomicI32,
    events: EventSink,
    signals: mpsc::UnboundedSender<MonitorSignal>,
    mut proxies: mpsc::UnboundedReceiver<NotificationProxyClient>,
) {
    loop {
        let unknown = lock_state.load(Ordering::Acquire) == LOCK_UNKNOWN;
        let wait = if unknown { LOCK_RETRY_INTERVAL } else { LOCK_POLL_INTERVAL };
        match notifications.as_mut() {
            Some(client) => match client.receive_notification_with_timeout(wait.as_secs()).await {
                Ok(_) => {}
                Err(IdeviceError::Heartbeat(idevice::HeartbeatError::Timeout)) => {}
                Err(error) => {
                    events.issue(format!("lock notification lost: {error}"));
                    notifications = None;
                    let _ = signals.send(MonitorSignal::CheckTunnel(None));
                }
            },
            None => tokio::select! {
                () = tokio::time::sleep(wait) => {
                    let _ = signals.send(MonitorSignal::CheckTunnel(None));
                }
                Some(client) = proxies.recv() => {
                    notifications = Some(client);
                }
            },
        }
        match read_password_protected(&*provider).await {
            Ok(locked) => {
                let next = lock_code(locked);
                if lock_state.swap(next, Ordering::AcqRel) != next {
                    events.emit(GENERATION_EVENT_LOCK_CHANGED);
                }
            }
            Err(cause) => events.issue(format!("lock read failed: {cause}")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn runtime() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap()
    }

    fn probe(alive: bool) -> (TunnelProbe, mpsc::UnboundedReceiver<MonitorSignal>) {
        let (signals, receiver) = mpsc::unbounded_channel();
        (TunnelProbe { signals, alive: Arc::new(AtomicBool::new(alive)) }, receiver)
    }

    #[test]
    fn a_sent_packet_stays_below_what_stops_the_tunnel_whatever_the_device_agrees_on() {
        assert_eq!(sent_segment_size(16000) + PACKET_HEADERS, 4096);
        assert_eq!(sent_segment_size(1280), 1220);
        assert_eq!(sent_segment_size(40), 0);
    }

    #[test]
    fn tunnel_names_match_the_json_field() {
        assert_eq!(Tunnel::Alive.as_str(), "alive");
        assert_eq!(Tunnel::Lost.as_str(), "lost");
    }

    #[test]
    fn a_probe_returns_what_the_serve_loop_answers() {
        for answer in [Tunnel::Alive, Tunnel::Lost] {
            runtime().block_on(async {
                let (probe, mut receiver) = probe(true);
                let serve = async {
                    if let Some(MonitorSignal::CheckTunnel(Some(reply))) = receiver.recv().await {
                        let _ = reply.send(answer);
                    }
                };
                let (tunnel, ()) = tokio::join!(probe.check(), serve);
                assert_eq!(tunnel, answer);
            });
        }
    }

    #[test]
    fn a_probe_on_a_gone_tunnel_is_lost_without_asking() {
        runtime().block_on(async {
            let (probe, mut receiver) = probe(false);
            assert_eq!(probe.check().await, Tunnel::Lost);
            assert!(receiver.try_recv().is_err());
        });
    }

    #[test]
    fn a_probe_whose_serve_loop_ended_is_lost() {
        runtime().block_on(async {
            let (probe, receiver) = probe(true);
            drop(receiver);
            assert_eq!(probe.check().await, Tunnel::Lost);
        });
    }

    #[test]
    fn a_probe_whose_reply_is_dropped_is_lost() {
        runtime().block_on(async {
            let (probe, mut receiver) = probe(true);
            let serve = async {
                // The serve loop ended mid-check: the reply sender is dropped unanswered.
                let _ = receiver.recv().await;
            };
            let (tunnel, ()) = tokio::join!(probe.check(), serve);
            assert_eq!(tunnel, Tunnel::Lost);
        });
    }

    fn ok_after(delay: Duration, elapsed: u128) -> BoxFuture<Result<u128, Failure>> {
        Box::pin(async move {
            tokio::time::sleep(delay).await;
            Ok(elapsed)
        })
    }

    /// The serve loop's shape: a check hanging for the whole 5 s budget must not stop a touch (100 ms of work) in
    /// the same select from completing on time.
    #[tokio::test(start_paused = true)]
    async fn a_hanging_check_does_not_stall_a_touch() {
        let started = tokio::time::Instant::now();
        let mut checks = TunnelChecks::new();
        let (reply, mut lock_answer) = oneshot::channel();
        checks.join(CheckWaiter::Signal(Some(reply)), || ok_after(PING_TIMEOUT, 5000));
        let touch = tokio::time::sleep(Duration::from_millis(100));
        tokio::pin!(touch);
        let mut touch_done_at = None;
        let mut check_done_at = None;
        while touch_done_at.is_none() || check_done_at.is_none() {
            tokio::select! {
                () = &mut touch, if touch_done_at.is_none() => {
                    touch_done_at = Some(started.elapsed());
                }
                finished = checks.finished(), if checks.is_running() => {
                    check_done_at = Some(started.elapsed());
                    assert_eq!(finished.answer(), CheckOutcome { lost: false, resubscribe: false, failure_detail: None });
                }
            }
        }
        assert_eq!(touch_done_at, Some(Duration::from_millis(100)));
        assert_eq!(check_done_at, Some(PING_TIMEOUT));
        assert_eq!(lock_answer.try_recv(), Ok(Tunnel::Alive));
    }

    #[tokio::test(start_paused = true)]
    async fn asks_during_a_running_check_join_it() {
        let mut checks = TunnelChecks::new();
        let mut starts = 0;
        let (ping, mut ping_answer) = oneshot::channel();
        let (probe, mut probe_answer) = oneshot::channel();
        checks.join(CheckWaiter::Ping(ping), || {
            starts += 1;
            ok_after(Duration::from_millis(40), 40)
        });
        checks.join(CheckWaiter::Signal(Some(probe)), || panic!("a second check was started"));
        checks.join(CheckWaiter::Signal(None), || panic!("a second check was started"));
        let outcome = checks.finished().await.answer();
        assert_eq!(starts, 1);
        assert_eq!(outcome, CheckOutcome { lost: false, resubscribe: true, failure_detail: None });
        assert_eq!(ping_answer.try_recv().unwrap().unwrap(), 40);
        assert_eq!(probe_answer.try_recv(), Ok(Tunnel::Alive));
        assert!(!checks.is_running());
        // The next ask starts a new check.
        let (ping, _answer) = oneshot::channel();
        let mut restarted = false;
        checks.join(CheckWaiter::Ping(ping), || {
            restarted = true;
            ok_after(Duration::ZERO, 0)
        });
        assert!(restarted);
    }

    #[tokio::test(start_paused = true)]
    async fn a_failed_check_loses_the_tunnel_for_every_waiter() {
        let mut checks = TunnelChecks::new();
        let (ping, mut ping_answer) = oneshot::channel();
        let (probe, mut probe_answer) = oneshot::channel();
        checks.join(CheckWaiter::Ping(ping), || {
            Box::pin(async { Err(("unavailable", "tunnel round trip timed out".to_string())) })
        });
        checks.join(CheckWaiter::Signal(Some(probe)), || unreachable!());
        let outcome = checks.finished().await.answer();
        assert_eq!(
            outcome,
            CheckOutcome {
                lost: true,
                resubscribe: false,
                failure_detail: Some("tunnel round trip timed out".to_string())
            }
        );
        assert_eq!(ping_answer.try_recv().unwrap().unwrap_err().0, "unavailable");
        assert_eq!(probe_answer.try_recv(), Ok(Tunnel::Lost));
    }

    #[tokio::test(start_paused = true)]
    async fn a_failed_swift_ping_alone_is_not_logged_as_a_check_failure() {
        let mut checks = TunnelChecks::new();
        let (ping, _answer) = oneshot::channel();
        checks.join(CheckWaiter::Ping(ping), || Box::pin(async { Err(("unavailable", "gone".to_string())) }));
        assert_eq!(checks.finished().await.answer().failure_detail, None);
    }

    #[tokio::test(start_paused = true)]
    async fn closing_cancels_the_check_and_releases_its_waiters() {
        let mut checks = TunnelChecks::new();
        let (ping, mut ping_answer) = oneshot::channel();
        checks.join(CheckWaiter::Ping(ping), || ok_after(PING_TIMEOUT, 1));
        drop(checks);
        assert_eq!(ping_answer.try_recv(), Err(oneshot::error::TryRecvError::Closed));
    }

    #[tokio::test(start_paused = true)]
    async fn drive_runs_the_slot_future_and_empties_the_slot() {
        let mut slot: Option<BoxFuture<u8>> = Some(Box::pin(async { 7 }));
        assert_eq!(drive(&mut slot).await, 7);
        assert!(slot.is_none());
    }

    #[test]
    fn an_issue_detail_with_a_nul_is_delivered_not_dropped() {
        use std::sync::Mutex;
        static SEEN: Mutex<Vec<String>> = Mutex::new(Vec::new());
        unsafe extern "C" fn record(_: *mut c_void, event: i32, detail: *const c_char) {
            assert_eq!(event, GENERATION_EVENT_ISSUE);
            let text = unsafe { CStr::from_ptr(detail) }.to_string_lossy().into_owned();
            SEEN.lock().unwrap().push(text);
        }
        let sink = EventSink { callback: Some(record), context: std::ptr::null_mut() };
        sink.issue("bad\0name".to_string());
        assert_eq!(SEEN.lock().unwrap().as_slice(), ["bad\u{FFFD}name"]);
    }
}
