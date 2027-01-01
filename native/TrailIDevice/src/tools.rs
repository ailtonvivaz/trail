//! The device tools of a physical iPhone over the generation's tunnel (ABI 9): apps,
//! processes, signals, icons and files through the vendored typed CoreDevice clients, plus two generic
//! primitives (`coredevice_invoke`, `coredevice_stream_open`) for the formats the daemon discovers and encodes
//! itself (openURL, process-termination monitor, VoiceOver).
//!
//! Like the HID and media actors, the tools actor is its own future polled beside the generation's serve loop
//! on the generation thread, so a slow request (an uninstall, a file pull) never starves pings or the lock
//! monitor. Each request is dispatched onto its own task on that runtime so a stalled domain (such as `appservice`
//! timing out for 15 s) never head-of-line-blocks unrelated domains (`CoreDeviceInvoke`, configuration,
//! pasteboard, files, location, icons). Service links stay open behind per-service mutexes between requests
//! (serializing calls to the same service without duplicating connections) and are dropped when a request fails
//! below the device's answer (a timeout or a cut link leaves half a message on the connection).
//! A channel (`TrailIDeviceChannel`) is the one handle type for everything that emits events: it owns its own
//! service link and a task on the same runtime, and is closed by `trail_idevice_channel_close`.
//!
//! Policy (target gating, confirmation, what may be launched or removed) lives in the daemon; this file
//! is mechanism. Nothing here unlocks the device.

use std::collections::{BTreeMap, HashMap};
use std::ffi::{CStr, c_char, c_void};
use std::io::Write as _;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::{Duration, Instant};

use futures::StreamExt;
use idevice::core_device::{
    AppIconTarget, AppServiceClient, CoreDeviceError, CoreDeviceServiceClient, Domain, FileServiceClient,
    IconServiceClient, ProcessToken,
};
use idevice::provider::RsdProvider;
use idevice::rsd::RsdHandshake;
use idevice::services::os_trace_relay::{OsTraceRelayClient, OsTraceRelayReceiver};
use idevice::tcp::handle::AdapterHandle;
use idevice::{IdeviceError, ReadWrite, RsdService};
use serde_json::{Map, Value as Json, json};
use tokio::sync::{Mutex, mpsc, oneshot};
use tokio::task::{JoinHandle, JoinSet};

use crate::log_share::{self, Processes, SharedLogs};
use crate::partial_file::{LengthGuardedReader, LimitedWriter, PartialFile, limit_failure};
use crate::tools_backoff::{Admit, Backoff, Change, Family, Outcome, fail_fast};
use crate::generation::{EventSink, Failure, Request, Tunnel, TunnelProbe, TrailIDeviceGeneration, submit};

/// Budget of connecting a service (TCP over the tunnel plus the XPC handshake).
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// Budget of one ordinary request with an answer (list apps, launch, icon, directory list).
const CALL_TIMEOUT: Duration = Duration::from_secs(15);
/// Budget of an uninstall (the device removes the bundle before it answers).
const UNINSTALL_TIMEOUT: Duration = Duration::from_secs(30);
/// Budget of one generic invocation.
const INVOKE_TIMEOUT: Duration = Duration::from_secs(20);
/// Budget of one file pull (the whole file is read into memory first).
const FILE_TIMEOUT: Duration = Duration::from_secs(120);
/// Bytes the file service sends before the 32-bit payload length of a `RetrieveFile` data stream.
const FILE_DATA_PREAMBLE_LEN: usize = 0x24;

const FILE_DATA_SERVICE: &str = "com.apple.coredevice.fileservice.data";

type Link = Box<dyn ReadWrite>;
type AppClient = AppServiceClient<Link>;
type IconClient = IconServiceClient<Link>;
type FileClient = FileServiceClient<Link>;
type CoreClient = CoreDeviceServiceClient<Link>;

// ---------------------------------------------------------------------------------------------
// Requests

/// One finite operation of the tools actor.
pub(crate) enum ToolOp {
    Apps { include_hidden: bool },
    Launch { bundle: String, arguments: Vec<String>, environment: Option<plist::Dictionary>, terminate_existing: bool },
    Processes,
    /// Running processes with the DVT `foregroundRunning` flag; see `tools_foreground`.
    ForegroundProcesses,
    Signal { pid: u32, signal: u32 },
    Uninstall { bundle: String },
    /// Installs the `.ipa` or `.app` at `local_path` (staged over AFC, then installation_proxy); see `tools_install`.
    Install { local_path: String },
    /// One app's installation_proxy lookup (schemes, entitlements, sizes); see `tools_install`.
    AppDetails { bundle: String },
    Icon { bundle: String, side: f32 },
    FileList { domain: Domain, identifier: String, path: String },
    FilePull { domain: Domain, identifier: String, path: String, destination: String, max_bytes: u64 },
    /// Generic CoreDevice invocation: `feature` and/or `action` (at least one), input already validated.
    Invoke { service: String, feature: Option<String>, action: Option<String>, input: plist::Dictionary },
    /// The device's log archive since `start_time` (unix seconds), at most `size_limit` bytes, written to `destination`
    /// (T1-b; see `logs.rs`).
    LogArchive { start_time: u64, size_limit: u64, destination: String },
    /// The general pasteboard, inlined up to 4 MiB, promised items counted (T2-b; see `tools_clipboard`).
    PasteboardGet,
    PasteboardSetText { text: String },
    /// Every readable appearance/accessibility setting (T2-c; see `tools_config`).
    ConfigRead,
    ConfigSet { change: crate::tools_config::ConfigChange },
    /// A location-simulation clear without a handle (T2-a; see `tools_location`).
    LocationClear,
    /// Turns HTTP recording off on the device without a handle (see `tools_http`).
    HttpArchiveClear,
}

/// What a finished operation answers: the JSON fields of the reply plus optional bytes (an icon PNG, the
/// binary plist of a generic output).
pub(crate) struct ToolOutput {
    fields: Json,
    bytes: Option<Vec<u8>>,
}

impl ToolOutput {
    pub(crate) fn fields(fields: Json) -> Self {
        Self { fields, bytes: None }
    }
}

/// One request for the tools actor.
pub(crate) enum ToolsCommand {
    Call { op: ToolOp, reply: oneshot::Sender<Result<ToolOutput, Probed>> },
    /// Opens a generic streaming invocation; the answer is the channel id.
    OpenChannel {
        service: String,
        feature: String,
        input: plist::Dictionary,
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
        reply: oneshot::Sender<Result<u64, Failure>>,
    },
    /// Opens the device log stream (`os_trace_relay`), optionally filtered on the device to one pid (T1-b); the
    /// answer is the channel id.
    OpenOsTrace {
        pid: Option<u32>,
        debug_lines: bool,
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
        reply: oneshot::Sender<Result<u64, Failure>>,
    },
    /// Opens the regional-change channel (the device's syslog, filtered; see `regional_watch`); the answer is the
    /// channel id.
    OpenRegionalWatch {
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
        reply: oneshot::Sender<Result<u64, Failure>>,
    },
    /// Ends a channel's task; answered once no callback of it can run anymore.
    CloseChannel { id: u64, reply: oneshot::Sender<()> },
    /// Opens the pasteboard change channel (T2-b); the answer is the channel id.
    OpenPasteboardChanges {
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
        reply: oneshot::Sender<Result<u64, Failure>>,
    },
    /// Opens the termination monitor of one process (see `tools_process`); the answer is the channel id.
    OpenProcessTermination {
        pid: u32,
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
        reply: oneshot::Sender<Result<u64, Failure>>,
    },
    /// Opens the Darwin-notification channel (P-e; see `tools_notify`); the answer is the channel id.
    OpenNotifications {
        names: Vec<String>,
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
        reply: oneshot::Sender<Result<u64, Failure>>,
    },
    /// Opens the CPU/memory channel (`sysmontap`, T2-d); `pid` selects the process row to report.
    OpenSysmon {
        pid: Option<u32>,
        interval_ms: u32,
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
        reply: oneshot::Sender<Result<u64, Failure>>,
    },
    /// Opens the frame-rate channel (`graphics.opengl`, T2-d).
    OpenGraphics {
        interval_ms: u32,
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
        reply: oneshot::Sender<Result<u64, Failure>>,
    },
    /// Records the HTTP requests of one process (see `tools_http`); `stops` carries the close of its handle.
    OpenHttpArchive {
        pid: u32,
        stops: mpsc::UnboundedReceiver<StopReply>,
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
        reply: oneshot::Sender<Result<u64, Failure>>,
    },
    /// Starts a location simulation (T2-a); the answer is the task id and the sender of its commands.
    OpenLocation {
        latitude: f64,
        longitude: f64,
        reply: oneshot::Sender<
            Result<(u64, mpsc::UnboundedSender<crate::tools_location::LocationCommand>), Failure>,
        >,
    },
}

/// A failed finite call with what the actor learned about the tunnel. `tunnel` is `Some` when the call
/// dropped a service link on a timeout or an I/O error (the actor then asked the serve loop to prove the tunnel)
/// or when the tunnel was already gone; `None` when the device answered with an error or the call never reached
/// the actor (nothing was probed, the daemon treats it as unknown).
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Probed {
    pub(crate) failure: Failure,
    pub(crate) tunnel: Option<Tunnel>,
}

impl Probed {
    /// A failure of a generation that is gone (closed, or its thread ended): the tunnel is lost.
    pub(crate) fn gone(failure: Failure) -> Self {
        Self { failure, tunnel: Some(Tunnel::Lost) }
    }
}

impl From<Failure> for Probed {
    fn from(failure: Failure) -> Self {
        Self { failure, tunnel: None }
    }
}

/// Whether a failure means a service link was dropped (timeout or I/O), so the tunnel is worth proving. A device
/// error (`refused`), a missing service (`unsupported`), a shape we cannot read (`other`) and our own rejections
/// leave the link usable and say nothing about the tunnel.
pub(crate) fn drops_link(failure: &Failure) -> bool {
    matches!(failure.0, "timeout" | "unavailable")
}

/// What the generation's serve loop sends the tools actor.
pub(crate) enum ToolsMsg {
    Command(ToolsCommand),
    /// The tunnel is gone: answer every request `unavailable` from now on (channels end by themselves, their
    /// links fail).
    TunnelLost,
}

// ---------------------------------------------------------------------------------------------
// Channels

/// Called on the generation thread with one event as a NUL-terminated JSON string valid only during the call.
pub type TrailIDeviceChannelCallback = Option<unsafe extern "C" fn(context: *mut c_void, event_json: *const c_char)>;

/// Where a channel's task answers whether the device stopped what the channel had turned on.
pub(crate) type StopReply = oneshot::Sender<Result<(), Failure>>;

/// State shared between the caller-facing handle and the channel task.
pub(crate) struct ChannelShared {
    closed: AtomicBool,
}

impl ChannelShared {
    pub(crate) fn new() -> Self {
        Self { closed: AtomicBool::new(false) }
    }

    #[cfg(test)]
    pub(crate) fn close_for_test(&self) {
        self.closed.store(true, Ordering::Release);
    }
}

/// The channel callback and its context, moved to the channel task. The context is the caller's: it stays valid until
/// `trail_idevice_channel_close` returns (or the generation closes), which ends the task first.
#[derive(Clone, Copy)]
pub(crate) struct ChannelSink {
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
}

// SAFETY: the context is only handed back to the callback; the caller keeps it alive and thread-safe until
// close returns (documented on the C ABI).
unsafe impl Send for ChannelSink {}
unsafe impl Sync for ChannelSink {}

impl ChannelSink {
    pub(crate) fn new(callback: TrailIDeviceChannelCallback, context: *mut c_void) -> Self {
        Self { callback, context }
    }

    /// Delivers one event unless the channel was closed. Returns whether it was open.
    pub(crate) fn deliver(&self, shared: &ChannelShared, event: &Json) -> bool {
        if shared.closed.load(Ordering::Acquire) {
            return false;
        }
        if let Some(callback) = self.callback {
            let text = crate::c_string(event.to_string());
            unsafe { callback(self.context, text.as_ptr()) };
        }
        true
    }
}

/// The task of one generic streaming invocation. Ends with a terminal `ended` event, unless closed first.
async fn run_channel(
    mut client: CoreClient,
    feature: String,
    input: plist::Dictionary,
    sink: ChannelSink,
    shared: Arc<ChannelShared>,
) {
    let mut stream = std::pin::pin!(client.invoke_streaming_with_plist(feature, input));
    let error = loop {
        match stream.next().await {
            Some(Ok(value)) => match plist_json(&value) {
                Ok(json) => {
                    if !sink.deliver(&shared, &json!({"kind": "element", "value": json})) {
                        return;
                    }
                }
                Err(too_deep) => break Some(too_deep.failure()),
            },
            Some(Err(error)) => break Some(failure(&error)),
            None => break None,
        }
    };
    let error = error.map(|(kind, message)| json!({"kind": kind, "message": message}));
    sink.deliver(&shared, &json!({"kind": "ended", "error": error}));
}

// ---------------------------------------------------------------------------------------------
// Actor

type ServiceSlot<C> = Arc<Mutex<Option<C>>>;

struct ChannelTable {
    shutting_down: bool,
    next_id: u64,
    tasks: HashMap<u64, JoinHandle<()>>,
}

impl ChannelTable {
    fn new() -> Self {
        Self { shutting_down: false, next_id: 1, tasks: HashMap::new() }
    }

    fn register(&mut self, task: JoinHandle<()>) -> Result<u64, JoinHandle<()>> {
        if self.shutting_down {
            return Err(task);
        }
        let id = self.next_id;
        self.next_id += 1;
        self.tasks.insert(id, task);
        Ok(id)
    }

    fn take(&mut self, id: u64) -> Option<JoinHandle<()>> {
        self.tasks.remove(&id)
    }

    fn shutdown(&mut self) -> Vec<JoinHandle<()>> {
        self.shutting_down = true;
        self.tasks.drain().map(|(_, task)| task).collect()
    }
}

#[derive(Clone)]
struct ToolsContext {
    adapter: AdapterHandle,
    rsd: RsdHandshake,
    events: EventSink,
    probe: TunnelProbe,
    lost: Arc<AtomicBool>,
    apps: ServiceSlot<AppClient>,
    icons: ServiceSlot<IconClient>,
    /// Generic invocation links by RSD service name (one mutex per service so unrelated services run concurrently).
    services: Arc<StdMutex<HashMap<String, ServiceSlot<CoreClient>>>>,
    channels: Arc<StdMutex<ChannelTable>>,
    /// Backoff per device service family after a timeout (`tools_backoff`).
    backoff: Arc<StdMutex<Backoff>>,
    /// The log stream every reader without debug lines follows.
    logs: SharedLogs,
}

/// The tools actor: dispatches each request onto its own task on the generation's runtime so a slow or hung
/// domain (such as `appservice`) never blocks unrelated calls, `TunnelLost`, or `CloseChannel`. Ends when its
/// channel closes, aborting every in-flight task and open channel (callbacks never run after generation close).
pub(crate) async fn run_tools(
    adapter: AdapterHandle,
    rsd: RsdHandshake,
    messages: mpsc::UnboundedReceiver<ToolsMsg>,
    events: EventSink,
    probe: TunnelProbe,
) {
    let lost = Arc::new(AtomicBool::new(false));
    let channels = Arc::new(StdMutex::new(ChannelTable::new()));
    let logs = SharedLogs::new(log_share::LINGER);
    let ctx = ToolsContext {
        adapter,
        rsd,
        events,
        probe,
        lost: lost.clone(),
        apps: Arc::new(Mutex::new(None)),
        icons: Arc::new(Mutex::new(None)),
        services: Arc::new(StdMutex::new(HashMap::new())),
        channels: channels.clone(),
        backoff: Arc::new(StdMutex::new(Backoff::default())),
        logs: logs.clone(),
    };
    run_tools_loop(messages, lost, channels, move |command, inflight| ctx.dispatch(command, inflight)).await;
    logs.close().await;
}

async fn run_tools_loop(
    mut messages: mpsc::UnboundedReceiver<ToolsMsg>,
    lost: Arc<AtomicBool>,
    channels: Arc<StdMutex<ChannelTable>>,
    mut dispatch: impl FnMut(ToolsCommand, &mut JoinSet<()>),
) {
    tokio::task::LocalSet::new()
        .run_until(async move {
            let mut inflight = JoinSet::new();
            loop {
                tokio::select! {
                    message = messages.recv() => match message {
                        Some(ToolsMsg::TunnelLost) => lost.store(true, Ordering::Release),
                        Some(ToolsMsg::Command(ToolsCommand::CloseChannel { id, reply })) => {
                            let task = channels.lock().expect("channel table lock poisoned").take(id);
                            if let Some(task) = task {
                                task.abort();
                                // Single-threaded runtime: once the task is gone no callback of it is running.
                                let _ = task.await;
                            }
                            let _ = reply.send(());
                        }
                        Some(ToolsMsg::Command(command)) => dispatch(command, &mut inflight),
                        None => break,
                    },
                    Some(_) = inflight.join_next(), if !inflight.is_empty() => {}
                }
            }
            let open_channels = channels.lock().expect("channel table lock poisoned").shutdown();
            for task in &open_channels {
                task.abort();
            }
            inflight.shutdown().await;
            for task in open_channels {
                let _ = task.await;
            }
        })
        .await;
}

fn tunnel_closed() -> Failure {
    ("unavailable", "the tunnel to the device is closed".to_string())
}

fn core_slot_for(
    services: &StdMutex<HashMap<String, ServiceSlot<CoreClient>>>,
    service: &str,
) -> ServiceSlot<CoreClient> {
    let mut map = services.lock().expect("services map lock poisoned");
    map.entry(service.to_string()).or_insert_with(|| Arc::new(Mutex::new(None))).clone()
}

impl ToolsContext {
    fn is_lost(&self) -> bool {
        self.lost.load(Ordering::Acquire)
    }

    /// Runs one device service call through the family's backoff (`tools_backoff`): during a window it fails fast
    /// with kind `backoff` and no device traffic; otherwise it runs and its outcome feeds the backoff. The transitions
    /// go to the debug log.
    async fn gated<T>(
        &self,
        family: Family,
        run: impl std::future::Future<Output = Result<T, Failure>>,
    ) -> Result<T, Failure> {
        let admitted = self.backoff.lock().expect("backoff lock poisoned").admit(&family, Instant::now());
        let probe = match admitted {
            Admit::Wait { retry_after } => return Err(fail_fast(&family, retry_after)),
            Admit::Go { probe } => probe,
        };
        let result = run.await;
        let change = self.backoff.lock().expect("backoff lock poisoned").record(
            &family,
            Instant::now(),
            Outcome::of(&result),
            probe,
        );
        match change {
            Some(Change::Entered(window)) => self.events.issue(format!(
                "{} backoff: entered after a timeout, window {}s",
                family.label(),
                window.as_secs()
            )),
            Some(Change::Extended(window)) => self.events.issue(format!(
                "{} backoff: still not answering, window extended to {}s",
                family.label(),
                window.as_secs()
            )),
            Some(Change::Left) => self.events.issue(format!("{} backoff: answered, back to normal", family.label())),
            None => {}
        }
        result
    }

    fn tunnel(&self) -> (AdapterHandle, RsdHandshake) {
        (self.adapter.clone(), self.rsd.clone())
    }

    fn dispatch(&self, command: ToolsCommand, inflight: &mut JoinSet<()>) {
        match command {
            ToolsCommand::Call { op, reply } => {
                if self.is_lost() {
                    let _ = reply.send(Err(Probed { failure: tunnel_closed(), tunnel: Some(Tunnel::Lost) }));
                    return;
                }
                let ctx = self.clone();
                inflight.spawn_local(async move {
                    let result = if ctx.is_lost() {
                        Err(Probed { failure: tunnel_closed(), tunnel: Some(Tunnel::Lost) })
                    } else {
                        let family = Family::of_op(&op);
                        match ctx.gated(family, ctx.call(op)).await {
                            Ok(output) => Ok(output),
                            Err(failure) => Err(ctx.probed(failure).await),
                        }
                    };
                    let _ = reply.send(result);
                });
            }
            ToolsCommand::OpenChannel { service, feature, input, sink, shared, reply } => {
                self.spawn_open(inflight, Family::of_service(&service), reply, move |ctx| async move {
                    let client = ctx.connect_core(&service).await?;
                    Ok(tokio::spawn(run_channel(client, feature, input, sink, shared)))
                });
            }
            ToolsCommand::OpenOsTrace { pid, debug_lines, sink, shared, reply } => {
                self.spawn_open(inflight, Family::OsTrace, reply, move |ctx| async move {
                    ctx.open_os_trace_task(pid, debug_lines, sink, shared).await
                });
            }
            ToolsCommand::OpenRegionalWatch { sink, shared, reply } => {
                self.spawn_open(inflight, Family::OsTrace, reply, move |ctx| async move {
                    ctx.open_regional_watch_task(sink, shared).await
                });
            }
            ToolsCommand::OpenPasteboardChanges { sink, shared, reply } => {
                self.spawn_open(inflight, Family::Pasteboard, reply, move |ctx| async move {
                    let (mut adapter, mut rsd) = ctx.tunnel();
                    crate::tools_clipboard::open_changes(&mut adapter, &mut rsd, &ctx.events, sink, shared).await
                });
            }
            ToolsCommand::OpenProcessTermination { pid, sink, shared, reply } => {
                self.spawn_open(inflight, Family::AppService, reply, move |ctx| async move {
                    let client = ctx.connect_core(crate::tools_process::SERVICE).await?;
                    Ok(tokio::spawn(crate::tools_process::run(client, pid, sink, shared)))
                });
            }
            ToolsCommand::OpenNotifications { names, sink, shared, reply } => {
                self.spawn_open(inflight, Family::Notifications, reply, move |ctx| async move {
                    let (mut adapter, mut rsd) = ctx.tunnel();
                    crate::tools_notify::open(&mut adapter, &mut rsd, names, sink, shared).await
                });
            }
            ToolsCommand::OpenSysmon { pid, interval_ms, sink, shared, reply } => {
                self.spawn_open(inflight, Family::Instruments, reply, move |ctx| async move {
                    let (mut adapter, mut rsd) = ctx.tunnel();
                    crate::tools_perf::open_sysmon(
                        &mut adapter,
                        &mut rsd,
                        &ctx.events,
                        pid,
                        interval_ms,
                        sink,
                        shared,
                    )
                    .await
                });
            }
            ToolsCommand::OpenGraphics { interval_ms, sink, shared, reply } => {
                self.spawn_open(inflight, Family::Instruments, reply, move |ctx| async move {
                    let (mut adapter, mut rsd) = ctx.tunnel();
                    crate::tools_perf::open_graphics(&mut adapter, &mut rsd, &ctx.events, interval_ms, sink, shared).await
                });
            }
            ToolsCommand::OpenHttpArchive { pid, stops, sink, shared, reply } => {
                self.spawn_open(inflight, Family::Instruments, reply, move |ctx| async move {
                    let (mut adapter, mut rsd) = ctx.tunnel();
                    crate::tools_http::open(&mut adapter, &mut rsd, &ctx.events, pid, stops, sink, shared).await
                });
            }
            ToolsCommand::OpenLocation { latitude, longitude, reply } => {
                if self.is_lost() {
                    let _ = reply.send(Err(tunnel_closed()));
                    return;
                }
                let ctx = self.clone();
                inflight.spawn_local(async move {
                    let (mut adapter, mut rsd) = ctx.tunnel();
                    let opened = ctx
                        .gated(
                            Family::Instruments,
                            crate::tools_location::open(&mut adapter, &mut rsd, &ctx.events, latitude, longitude),
                        )
                        .await;
                    let result =
                        match opened
                        {
                            Ok((task, commands)) => ctx.register_channel(task).await.map(|id| (id, commands)),
                            Err(failure) => Err(failure),
                        };
                    let _ = reply.send(result);
                });
            }
            ToolsCommand::CloseChannel { .. } => {
                unreachable!("CloseChannel is handled directly in run_tools_loop");
            }
        }
    }

    fn spawn_open<F, Fut>(
        &self,
        inflight: &mut JoinSet<()>,
        family: Family,
        reply: oneshot::Sender<Result<u64, Failure>>,
        open: F,
    ) where
        F: FnOnce(ToolsContext) -> Fut + 'static,
        Fut: std::future::Future<Output = Result<JoinHandle<()>, Failure>> + 'static,
    {
        if self.is_lost() {
            let _ = reply.send(Err(tunnel_closed()));
            return;
        }
        let ctx = self.clone();
        inflight.spawn_local(async move {
            let result = match ctx.gated(family, open(ctx.clone())).await {
                Ok(task) => ctx.register_channel(task).await,
                Err(failure) => Err(failure),
            };
            let _ = reply.send(result);
        });
    }

    async fn register_channel(&self, task: JoinHandle<()>) -> Result<u64, Failure> {
        if self.is_lost() {
            task.abort();
            let _ = task.await;
            return Err(tunnel_closed());
        }
        let inserted = self.channels.lock().expect("channel table lock poisoned").register(task);
        match inserted {
            Ok(id) => Ok(id),
            Err(task) => {
                task.abort();
                let _ = task.await;
                Err(tunnel_closed())
            }
        }
    }

    /// Tells the serve loop a link was dropped and waits (bounded) for whether the tunnel survived; a failure
    /// that left the link usable is not probed.
    async fn probed(&self, failure: Failure) -> Probed {
        if !drops_link(&failure) {
            return failure.into();
        }
        let tunnel = if self.is_lost() { Tunnel::Lost } else { self.probe.check().await };
        self.events.issue(format!("{} ({}): tunnel {}", failure.1, failure.0, tunnel.as_str()));
        Probed { failure, tunnel: Some(tunnel) }
    }

    async fn take_client<C>(
        &self,
        slot: &mut Option<C>,
        connect: impl std::future::Future<Output = Result<C, Failure>>,
    ) -> Result<C, Failure> {
        if self.is_lost() {
            return Err(tunnel_closed());
        }
        if let Some(client) = slot.take() {
            return Ok(client);
        }
        connect.await
    }

    async fn open_link(&self, service: &str) -> Result<Link, Failure> {
        let port = self
            .rsd
            .services
            .get(service)
            .map(|entry| entry.port)
            .ok_or_else(|| ("unsupported", format!("the device does not offer {service}")))?;
        let mut adapter = self.adapter.clone();
        match tokio::time::timeout(CONNECT_TIMEOUT, adapter.connect_to_service_port(port)).await {
            Ok(Ok(link)) => Ok(link),
            Ok(Err(error)) => Err(failure(&error)),
            Err(_) => Err(("timeout", format!("connecting to {service} timed out"))),
        }
    }

    async fn connect_core(&self, service: &str) -> Result<CoreClient, Failure> {
        let link = self.open_link(service).await?;
        match tokio::time::timeout(CONNECT_TIMEOUT, CoreClient::new(link)).await {
            Ok(Ok(client)) => Ok(client),
            Ok(Err(error)) => Err(failure(&error)),
            Err(_) => Err(("timeout", format!("the {service} handshake timed out"))),
        }
    }

    async fn connect_app(&self) -> Result<AppClient, Failure> {
        let (mut adapter, mut rsd) = self.tunnel();
        match tokio::time::timeout(CONNECT_TIMEOUT, AppClient::connect_rsd(&mut adapter, &mut rsd)).await {
            Ok(Ok(client)) => Ok(client),
            Ok(Err(error)) => Err(failure(&error)),
            Err(_) => Err(("timeout", "connecting the app service timed out".to_string())),
        }
    }

    async fn connect_icon(&self) -> Result<IconClient, Failure> {
        let (mut adapter, mut rsd) = self.tunnel();
        match tokio::time::timeout(CONNECT_TIMEOUT, IconClient::connect_rsd(&mut adapter, &mut rsd)).await {
            Ok(Ok(client)) => Ok(client),
            Ok(Err(error)) => Err(failure(&error)),
            Err(_) => Err(("timeout", "connecting the icon service timed out".to_string())),
        }
    }

    /// A file service link with a session on `domain` (one per operation: sessions are domain-scoped).
    async fn file_client(&self, domain: Domain, identifier: &str) -> Result<FileClient, Failure> {
        let (mut adapter, mut rsd) = self.tunnel();
        let connect = tokio::time::timeout(CONNECT_TIMEOUT, FileClient::connect_rsd(&mut adapter, &mut rsd));
        let mut client = match connect.await {
            Ok(Ok(client)) => client,
            Ok(Err(error)) => return Err(failure(&error)),
            Err(_) => return Err(("timeout", "connecting the file service timed out".to_string())),
        };
        match tokio::time::timeout(CALL_TIMEOUT, client.create_session(domain, identifier)).await {
            Ok(Ok(_)) => Ok(client),
            Ok(Err(error)) => {
                self.events.issue(format!("file session on {domain:?} failed: {error}"));
                Err(failure(&error))
            }
            Err(_) => Err(("timeout", "the file session timed out".to_string())),
        }
    }

    async fn call(&self, op: ToolOp) -> Result<ToolOutput, Failure> {
        match op {
            ToolOp::Apps { include_hidden } => {
                // `installation_proxy`, never the appservice `listapps` (it wedges the device's appservice on
                // iOS 27.3; see `tools_install`).
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_install::list(&mut adapter, &mut rsd, &self.events, include_hidden)
                    .await
                    .map(ToolOutput::fields)
            }
            ToolOp::Launch { bundle, arguments, environment, terminate_existing } => {
                let mut guard = self.apps.lock().await;
                let mut client = self.take_client(&mut guard, self.connect_app()).await?;
                let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
                let outcome = tokio::time::timeout(
                    CALL_TIMEOUT,
                    client.launch_application(bundle, &arguments, terminate_existing, false, environment, None, None),
                )
                .await;
                let launched = settle(&mut guard, client, outcome, &self.events, "launch application")?;
                Ok(ToolOutput::fields(json!({"launch": {
                    "pid": launched.pid,
                    "processIdentifierVersion": launched.process_identifier_version,
                    "executable": launched.executable_url.relative,
                }})))
            }
            ToolOp::Processes => {
                let processes: Vec<Json> = self
                    .processes()
                    .await?
                    .iter()
                    .map(|process| {
                        json!({
                            "pid": process.pid,
                            "executable": process.executable_url.as_ref().map(|url| url.relative.clone()),
                        })
                    })
                    .collect();
                Ok(ToolOutput::fields(json!({"processes": processes})))
            }
            ToolOp::ForegroundProcesses => {
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_foreground::read(&mut adapter, &mut rsd, &self.events).await
            }
            ToolOp::Signal { pid, signal } => {
                let mut guard = self.apps.lock().await;
                let mut client = self.take_client(&mut guard, self.connect_app()).await?;
                let outcome = tokio::time::timeout(CALL_TIMEOUT, client.send_signal(pid, signal)).await;
                let sent = settle(&mut guard, client, outcome, &self.events, "send signal")?;
                Ok(ToolOutput::fields(json!({"signal": {"pid": sent.process.pid, "signal": sent.signal}})))
            }
            ToolOp::Uninstall { bundle } => {
                let mut guard = self.apps.lock().await;
                let mut client = self.take_client(&mut guard, self.connect_app()).await?;
                // The device gives no answer body, success or not: the caller confirms by listing the apps.
                let outcome = tokio::time::timeout(UNINSTALL_TIMEOUT, client.uninstall_app(bundle)).await;
                settle(&mut guard, client, outcome, &self.events, "uninstall application")?;
                Ok(ToolOutput::fields(json!({})))
            }
            ToolOp::Install { local_path } => {
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_install::install(&mut adapter, &mut rsd, &self.events, &local_path)
                    .await
                    .map(ToolOutput::fields)
            }
            ToolOp::AppDetails { bundle } => {
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_install::details(&mut adapter, &mut rsd, &self.events, &bundle)
                    .await
                    .map(ToolOutput::fields)
            }
            ToolOp::Icon { bundle, side } => {
                let mut guard = self.icons.lock().await;
                let mut client = self.take_client(&mut guard, self.connect_icon()).await?;
                let outcome = tokio::time::timeout(
                    CALL_TIMEOUT,
                    client.fetch_icon(AppIconTarget::BundleIdentifier(bundle), side, side, 1.0, true),
                )
                .await;
                let icon = settle(&mut guard, client, outcome, &self.events, "fetch icon")?;
                let fields = json!({"icon": {
                    "pixelWidth": icon.pixel_size.0,
                    "pixelHeight": icon.pixel_size.1,
                    "isPlaceholder": icon.is_placeholder,
                }});
                Ok(ToolOutput { fields, bytes: Some(Vec::<u8>::from(icon.png_data)) })
            }
            ToolOp::FileList { domain, identifier, path } => {
                let mut client = self.file_client(domain, &identifier).await?;
                match tokio::time::timeout(CALL_TIMEOUT, client.retrieve_directory_list(&path)).await {
                    Ok(Ok(entries)) => Ok(ToolOutput::fields(json!({"entries": entries}))),
                    Ok(Err(error)) => {
                        self.events.issue(format!("list {path} in {domain:?} failed: {error}"));
                        Err(failure(&error))
                    }
                    Err(_) => Err(("timeout", format!("listing {path} timed out"))),
                }
            }
            ToolOp::FilePull { domain, identifier, path, destination, max_bytes } => {
                let port = self
                    .rsd
                    .services
                    .get(FILE_DATA_SERVICE)
                    .map(|entry| entry.port)
                    .ok_or_else(|| ("unsupported", format!("the device does not offer {FILE_DATA_SERVICE}")))?;
                let mut client = self.file_client(domain, &identifier).await?;
                let mut adapter = self.adapter.clone();
                // The vendor reads the payload length the device announces and allocates that much before reading
                // a byte; the guard fails the read when the announcement passes `max_bytes`, so the allocation
                // (and the file) never exceeds the ceiling.
                let oversized = Arc::new(AtomicBool::new(false));
                let guard = oversized.clone();
                let outcome = tokio::time::timeout(
                    FILE_TIMEOUT,
                    client.retrieve_file(&path, || async move {
                        let stream = adapter.connect_to_service_port(port).await?;
                        Ok(LengthGuardedReader::new(stream, FILE_DATA_PREAMBLE_LEN, max_bytes, guard))
                    }),
                )
                .await;
                let bytes = match outcome {
                    Ok(Ok(bytes)) => bytes,
                    Ok(Err(_)) if oversized.load(Ordering::Relaxed) => {
                        self.events.issue(format!("pull {path} from {domain:?} refused: over {max_bytes} bytes"));
                        return Err(limit_failure(&format!("the file {path}"), max_bytes));
                    }
                    Ok(Err(error)) => {
                        self.events.issue(format!("pull {path} from {domain:?} failed: {error}"));
                        return Err(failure(&error));
                    }
                    Err(_) => return Err(("timeout", format!("pulling {path} timed out"))),
                };
                write_limited(&destination, &bytes, max_bytes, &self.events)?;
                Ok(ToolOutput::fields(json!({"pulled": {"bytes": bytes.len()}})))
            }
            ToolOp::Invoke { service, feature, action, input } => self.invoke(service, feature, action, input).await,
            ToolOp::LogArchive { start_time, size_limit, destination } => {
                let client = self.os_trace_client().await?;
                crate::logs::write_archive(client, start_time, size_limit, &destination, &self.events).await
            }
            ToolOp::PasteboardGet => {
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_clipboard::get(&mut adapter, &mut rsd, &self.events).await
            }
            ToolOp::PasteboardSetText { text } => {
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_clipboard::set_text(&mut adapter, &mut rsd, &self.events, &text).await
            }
            ToolOp::ConfigRead => {
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_config::read_all(&mut adapter, &mut rsd, &self.events).await
            }
            ToolOp::ConfigSet { change } => {
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_config::apply(&mut adapter, &mut rsd, &self.events, change).await
            }
            ToolOp::LocationClear => {
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_location::clear_once(&mut adapter, &mut rsd, &self.events).await
            }
            ToolOp::HttpArchiveClear => {
                let (mut adapter, mut rsd) = self.tunnel();
                crate::tools_http::clear_once(&mut adapter, &mut rsd).await
            }
        }
    }

    async fn invoke(
        &self,
        service: String,
        feature: Option<String>,
        action: Option<String>,
        input: plist::Dictionary,
    ) -> Result<ToolOutput, Failure> {
        let slot = core_slot_for(&self.services, &service);
        let mut guard = slot.lock().await;
        let mut client = self.take_client(&mut guard, self.connect_core(&service)).await?;
        let outcome = tokio::time::timeout(INVOKE_TIMEOUT, async {
            match (feature, action) {
                (Some(feature), Some(action)) => client.invoke_with_plist_action(feature, input, action).await,
                (Some(feature), None) => client.invoke_with_plist(feature, input).await,
                (None, Some(action)) => client.invoke_action_with_plist(action, input).await,
                (None, None) => Err(IdeviceError::UnexpectedResponse("no feature or action to invoke".into())),
            }
        })
        .await;
        let output = settle(&mut guard, client, outcome, &self.events, &format!("invoke on {service}"))?;
        drop(guard);
        let mut bytes = Vec::new();
        plist::to_writer_binary(&mut bytes, &output)
            .map_err(|error| ("other", format!("the output plist could not be encoded: {error}")))?;
        Ok(ToolOutput { fields: json!({}), bytes: Some(bytes) })
    }

    /// A fresh `os_trace_relay` link over the tunnel (never reused: a stream or an archive consumes it).
    async fn os_trace_client(&self) -> Result<OsTraceRelayClient, Failure> {
        let (mut adapter, mut rsd) = self.tunnel();
        let connect = OsTraceRelayClient::connect_rsd(&mut adapter, &mut rsd);
        match tokio::time::timeout(CONNECT_TIMEOUT, connect).await {
            Ok(Ok(client)) => Ok(client),
            Ok(Err(error)) => {
                self.events.issue(format!("connecting os_trace_relay failed: {error}"));
                Err(failure(&error))
            }
            Err(_) => Err(("timeout", "connecting the log relay timed out".to_string())),
        }
    }

    /// Starts a stream of `pid` (`None`: the whole device) on its own link.
    async fn os_trace(&self, pid: Option<u32>, debug_lines: bool) -> Result<OsTraceRelayReceiver, Failure> {
        let client = self.os_trace_client().await?;
        match tokio::time::timeout(CALL_TIMEOUT, client.start_trace_with(pid, debug_lines)).await {
            Ok(Ok(receiver)) => Ok(receiver),
            Ok(Err(error)) => {
                self.events.issue(format!("starting the log stream failed: {error}"));
                Err(failure(&error))
            }
            Err(_) => Err(("timeout", "starting the log stream timed out".to_string())),
        }
    }

    async fn open_os_trace_task(
        &self,
        pid: Option<u32>,
        debug_lines: bool,
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
    ) -> Result<JoinHandle<()>, Failure> {
        let followed = if debug_lines {
            SharedLogs::new(Duration::ZERO).follow(Processes::All, self.os_trace(pid, true)).await?
        } else {
            let processes = pid.map_or(Processes::All, |pid| Processes::Only(vec![pid]));
            self.logs.follow(processes, self.os_trace(None, false)).await?
        };
        Ok(tokio::spawn(crate::logs::run_log_channel(followed, sink, shared)))
    }

    async fn open_regional_watch_task(
        &self,
        sink: ChannelSink,
        shared: Arc<ChannelShared>,
    ) -> Result<JoinHandle<()>, Failure> {
        let opening = async {
            let processes = self.processes().await?;
            let executables = processes.iter().filter_map(|process| {
                Some((process.pid, process.executable_url.as_ref()?.relative.as_str()))
            });
            let pids = crate::regional_watch::followed(executables);
            if pids.is_empty() {
                return Err(("unavailable", "no process that logs regional changes is running".to_string()));
            }
            if pids.len() < crate::regional_watch::PROCESSES.len() {
                self.events.issue(format!("the regional watch found {} of its processes", pids.len()));
            }
            self.logs.follow(Processes::Only(pids), self.os_trace(None, false)).await
        };
        match tokio::time::timeout(CONNECT_TIMEOUT + CALL_TIMEOUT, opening).await {
            Ok(followed) => Ok(crate::regional_watch::spawn(followed?, sink, shared)),
            Err(_) => Err(("timeout", "starting the regional watch timed out".to_string())),
        }
    }

    async fn processes(&self) -> Result<Vec<ProcessToken>, Failure> {
        let mut guard = self.apps.lock().await;
        let mut client = self.take_client(&mut guard, self.connect_app()).await?;
        let outcome = tokio::time::timeout(CALL_TIMEOUT, client.list_processes()).await;
        settle(&mut guard, client, outcome, &self.events, "list processes")
    }
}

/// Puts the link back when the call succeeded or the device answered with an error (the connection is clean);
/// drops it otherwise. Failures are logged for the debug log (never a silent drop).
fn settle<C, T>(
    slot: &mut Option<C>,
    client: C,
    outcome: Result<Result<T, IdeviceError>, tokio::time::error::Elapsed>,
    events: &EventSink,
    what: &str,
) -> Result<T, Failure> {
    match outcome {
        Ok(Ok(value)) => {
            *slot = Some(client);
            Ok(value)
        }
        Ok(Err(error)) => {
            if matches!(error, IdeviceError::CoreDevice(CoreDeviceError::DeviceError(_))) {
                *slot = Some(client);
            }
            events.issue(format!("{what} failed: {error}"));
            Err(failure(&error))
        }
        Err(_) => {
            events.issue(format!("{what} timed out; the service link was dropped"));
            Err(("timeout", format!("{what} timed out")))
        }
    }
}

/// How a library error is told to the daemon. `refused`: the device answered with an error (nothing happened);
/// `unsupported`: the device does not offer the service; `unavailable`: the link failed; `other`: an answer
/// of a shape we cannot read.
pub(crate) fn failure(error: &IdeviceError) -> Failure {
    match error {
        IdeviceError::ServiceNotFound => ("unsupported", "the device does not offer this service".to_string()),
        IdeviceError::CoreDevice(CoreDeviceError::DeviceError(message)) => ("refused", message.clone()),
        IdeviceError::CoreDevice(_) | IdeviceError::UnexpectedResponse(_) => ("other", error.to_string()),
        _ => ("unavailable", error.to_string()),
    }
}

/// Writes `bytes` to `destination` through a private sibling `.part` file (see `partial_file`), refusing more than
/// `limit` bytes, so a failed pull never leaves a partial file under the final name or beside it.
pub(crate) fn write_limited(destination: &str, bytes: &[u8], limit: u64, events: &EventSink) -> Result<(), Failure> {
    let mut partial = PartialFile::create(destination)
        .map_err(|error| ("other", format!("creating the partial file for {destination}: {error}")))?;
    let file = partial.take_file();
    let (mut writer, _counter) = LimitedWriter::new(file, limit);
    let written = writer.write_all(bytes).and_then(|()| writer.flush());
    let file = writer.into_inner();
    match written.and_then(|()| partial.commit(file)) {
        Ok(()) => Ok(()),
        Err(error) => {
            // `commit` consumed the handle on its own failure; the partial is gone with it (Drop). A write
            // failure leaves the handle here, so it is dropped (and the file removed) the same way.
            events.issue(format!("writing {destination} failed: {error}"));
            Err(("other", format!("writing {destination}: {error}")))
        }
    }
}

// ---------------------------------------------------------------------------------------------
// JSON and plist helpers

/// Nesting deeper than this is refused. The `plist` crate (1.10) bounds neither the nesting of XML documents nor
/// that of acyclic binary ones (binary only rejects reference cycles), so a malformed answer from the device could
/// otherwise recurse here until the stack ends. Real answers nest a handful of levels.
pub(crate) const MAX_PLIST_DEPTH: usize = 64;

/// A plist answer nested deeper than `MAX_PLIST_DEPTH`.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct PlistTooDeep;

impl std::fmt::Display for PlistTooDeep {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "the device answer nests deeper than {MAX_PLIST_DEPTH} levels")
    }
}

impl PlistTooDeep {
    /// How it is told to the daemon: an answer of a shape we cannot read.
    pub(crate) fn failure(&self) -> Failure {
        ("other", self.to_string())
    }
}

/// A plist value as JSON: data as base64, dates as their XML text, a UID as `{"uid":n}`. Refuses nesting beyond
/// `MAX_PLIST_DEPTH`.
pub(crate) fn plist_json(value: &plist::Value) -> Result<Json, PlistTooDeep> {
    plist_json_at(value, 0)
}

fn plist_json_at(value: &plist::Value, depth: usize) -> Result<Json, PlistTooDeep> {
    Ok(match value {
        plist::Value::Boolean(flag) => Json::Bool(*flag),
        plist::Value::Integer(integer) => integer
            .as_signed()
            .map(Json::from)
            .or_else(|| integer.as_unsigned().map(Json::from))
            .unwrap_or(Json::Null),
        plist::Value::Real(real) => serde_json::Number::from_f64(*real).map_or(Json::Null, Json::Number),
        plist::Value::String(text) => Json::String(text.clone()),
        plist::Value::Data(data) => Json::String(base64(data)),
        plist::Value::Date(date) => Json::String(date.to_xml_format()),
        plist::Value::Uid(uid) => json!({"uid": uid.get()}),
        plist::Value::Array(items) => {
            if depth >= MAX_PLIST_DEPTH {
                return Err(PlistTooDeep);
            }
            Json::Array(items.iter().map(|item| plist_json_at(item, depth + 1)).collect::<Result<_, _>>()?)
        }
        plist::Value::Dictionary(dictionary) => {
            if depth >= MAX_PLIST_DEPTH {
                return Err(PlistTooDeep);
            }
            Json::Object(
                dictionary
                    .iter()
                    .map(|(key, value)| plist_json_at(value, depth + 1).map(|json| (key.clone(), json)))
                    .collect::<Result<Map<_, _>, _>>()?,
            )
        }
        _ => Json::Null,
    })
}

fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let triple = (u32::from(chunk[0]) << 16)
            | (u32::from(chunk.get(1).copied().unwrap_or(0)) << 8)
            | u32::from(chunk.get(2).copied().unwrap_or(0));
        out.push(char::from(ALPHABET[(triple >> 18) as usize & 63]));
        out.push(char::from(ALPHABET[(triple >> 12) as usize & 63]));
        out.push(if chunk.len() > 1 { char::from(ALPHABET[(triple >> 6) as usize & 63]) } else { '=' });
        out.push(if chunk.len() > 2 { char::from(ALPHABET[triple as usize & 63]) } else { '=' });
    }
    out
}

/// Refuses what the vendored plist-to-XPC conversion cannot carry (it panics on them, and a panic aborts the
/// process): dates, UIDs and integers beyond `i64`.
pub(crate) fn check_encodable(value: &plist::Value) -> Result<(), String> {
    match value {
        plist::Value::Date(_) => Err("a date cannot be sent over XPC".to_string()),
        plist::Value::Uid(_) => Err("a UID cannot be sent over XPC".to_string()),
        plist::Value::Integer(integer) if integer.as_signed().is_none() => {
            Err("an integer beyond Int64 cannot be sent over XPC".to_string())
        }
        plist::Value::Array(items) => items.iter().try_for_each(check_encodable),
        plist::Value::Dictionary(dictionary) => dictionary.iter().try_for_each(|(_, value)| check_encodable(value)),
        _ => Ok(()),
    }
}

/// The input dictionary of a generic invocation from the plist bytes the daemon sent (XML or binary); empty input is an
/// empty dictionary.
pub(crate) fn parse_input(bytes: &[u8]) -> Result<plist::Dictionary, String> {
    if bytes.is_empty() {
        return Ok(plist::Dictionary::new());
    }
    let value = plist::Value::from_reader(std::io::Cursor::new(bytes))
        .map_err(|error| format!("the input is not a plist: {error}"))?;
    check_encodable(&value)?;
    value.into_dictionary().ok_or_else(|| "the input plist is not a dictionary".to_string())
}

fn parse_arguments(text: Option<&str>) -> Result<Vec<String>, String> {
    match text.map(str::trim).filter(|text| !text.is_empty()) {
        None => Ok(Vec::new()),
        Some(text) => serde_json::from_str::<Vec<String>>(text)
            .map_err(|error| format!("the arguments must be a JSON array of strings: {error}")),
    }
}

fn parse_environment(text: Option<&str>) -> Result<Option<plist::Dictionary>, String> {
    let Some(text) = text.map(str::trim).filter(|text| !text.is_empty()) else {
        return Ok(None);
    };
    let variables = serde_json::from_str::<BTreeMap<String, String>>(text)
        .map_err(|error| format!("the environment must be a JSON object of strings: {error}"))?;
    let mut dictionary = plist::Dictionary::new();
    for (name, value) in variables {
        dictionary.insert(name, plist::Value::String(value));
    }
    Ok(Some(dictionary))
}

/// The file domain of its name, with the identifier its container domains need.
fn parse_domain(name: &str, identifier: &str) -> Result<Domain, String> {
    let domain = Domain::from_name(name).ok_or_else(|| format!("unknown file domain {name}"))?;
    let needs_identifier = matches!(domain, Domain::AppDataContainer | Domain::AppGroupDataContainer);
    if needs_identifier && identifier.is_empty() {
        return Err(format!("the {name} domain needs an identifier"));
    }
    Ok(domain)
}

pub(crate) fn ok_json(fields: Json) -> String {
    let mut object = match fields {
        Json::Object(object) => object,
        _ => Map::new(),
    };
    object.insert("ok".to_string(), Json::Bool(true));
    object.insert("error".to_string(), Json::Null);
    Json::Object(object).to_string()
}

pub(crate) fn error_json(failure: &Failure) -> String {
    json!({"ok": false, "error": {"kind": failure.0, "message": failure.1}}).to_string()
}

/// `error_json` plus `"tunnel":"alive"|"lost"` when the actor proved the tunnel after dropping a link;
/// the field is absent when nothing was probed.
pub(crate) fn probed_error_json(probed: &Probed) -> String {
    json!({"ok": false, "error": probed_error_value(probed)}).to_string()
}

/// The `error` object of a failure's JSON: `kind`, `message` and, when probed, `tunnel`. Shared with the HID and
/// media replies, which wrap it in their own envelope.
pub(crate) fn probed_error_value(probed: &Probed) -> Json {
    let mut error = json!({"kind": probed.failure.0, "message": probed.failure.1});
    if let (Some(tunnel), Some(object)) = (probed.tunnel, error.as_object_mut()) {
        object.insert("tunnel".to_string(), Json::String(tunnel.as_str().to_string()));
    }
    error
}

// ---------------------------------------------------------------------------------------------
// C ABI

pub(crate) fn into_c(json: String) -> *mut c_char {
    crate::c_string_into_raw(json)
}

pub(crate) fn write_json(out: *mut *mut c_char, json: String) {
    if !out.is_null() {
        unsafe { *out = into_c(json) };
    }
}

pub(crate) fn rejected(message: impl Into<String>) -> String {
    error_json(&("rejected", message.into()))
}

/// A required C string argument; `None` when null or not UTF-8.
pub(crate) unsafe fn text<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() { None } else { unsafe { CStr::from_ptr(ptr) }.to_str().ok() }
}

/// Sends `op` to the tools actor and waits for its answer.
pub(crate) fn call(generation: &TrailIDeviceGeneration, op: ToolOp) -> Result<ToolOutput, Probed> {
    let (reply, answer) = oneshot::channel();
    submit(generation, Request::Tools(ToolsCommand::Call { op, reply }))?;
    answer
        .blocking_recv()
        .map_err(|_| Probed::from(("unavailable", "the generation thread ended".to_string())))?
}

/// Runs a finite operation whose answer is only JSON.
pub(crate) fn run_json(generation: &TrailIDeviceGeneration, op: ToolOp) -> *mut c_char {
    into_c(match call(generation, op) {
        Ok(output) => ok_json(output.fields),
        Err(probed) => probed_error_json(&probed),
    })
}

/// Copies `bytes` out for the daemon (free with `trail_idevice_bytes_free`).
fn leak_bytes(bytes: Vec<u8>, out_data: *mut *mut u8, out_len: *mut usize) {
    let len = bytes.len();
    let data = Box::into_raw(bytes.into_boxed_slice()).cast::<u8>();
    unsafe {
        *out_data = data;
        *out_len = len;
    }
}

/// Lists the installed apps, as a malloc'd JSON string (free with `trail_idevice_string_free`):
/// `{"ok":true,"apps":[{"bundleIdentifier","name","path","version":s|null,"bundleVersion":s|null,"isRemovable",
/// "isFirstParty","isDeveloperApp","isInternal","isHidden","isAppClip"}],"error":null}` or
/// `{"ok":false,"error":{"kind":"unavailable|refused|timeout|unsupported|other","message":"..."}}`. User and system
/// apps; App Clips and internal builds are not listed; `include_hidden` adds the hidden ones. Blocks (bounded to
/// 15 s). NULL only for a NULL handle.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_apps_json(
    generation: *const TrailIDeviceGeneration,
    include_hidden: bool,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    run_json(generation, ToolOp::Apps { include_hidden })
}

/// Launches `bundle`, ending a running instance first when `terminate_existing`. `args_json`: a JSON array of
/// strings (NULL = none); `env_json`: a JSON object of string values (NULL = none). Answers
/// `{"ok":true,"launch":{"pid":n,"processIdentifierVersion":n,"executable":"<relative path>"},"error":null}` or an
/// error like `trail_idevice_generation_apps_json`; invalid arguments are `rejected`. Blocks (bounded to 15 s).
///
/// # Safety
/// `generation` null or live; `bundle` a valid C string; `args_json`/`env_json` null or valid C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_app_launch_json(
    generation: *const TrailIDeviceGeneration,
    bundle: *const c_char,
    args_json: *const c_char,
    env_json: *const c_char,
    terminate_existing: bool,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let Some(bundle) = (unsafe { text(bundle) }).filter(|bundle| !bundle.is_empty()) else {
        return into_c(rejected("the bundle identifier is missing"));
    };
    let arguments = match parse_arguments(unsafe { text(args_json) }) {
        Ok(arguments) => arguments,
        Err(message) => return into_c(rejected(message)),
    };
    let environment = match parse_environment(unsafe { text(env_json) }) {
        Ok(environment) => environment,
        Err(message) => return into_c(rejected(message)),
    };
    run_json(
        generation,
        ToolOp::Launch { bundle: bundle.to_string(), arguments, environment, terminate_existing },
    )
}

/// Lists the running processes: `{"ok":true,"processes":[{"pid":n,"executable":"<path>"|null}],"error":null}` or an
/// error like `trail_idevice_generation_apps_json`. Blocks (bounded to 15 s).
///
/// # Safety
/// `generation` must be null or a live handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_processes_json(
    generation: *const TrailIDeviceGeneration,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    run_json(generation, ToolOp::Processes)
}

/// Sends `signal` (e.g. 15 SIGTERM, 9 SIGKILL) to process `pid`: `{"ok":true,"signal":{"pid":n,"signal":n},
/// "error":null}` or an error like `trail_idevice_generation_apps_json`. Which processes may be signalled is
/// the caller's policy. A zero pid or signal is `rejected`. Blocks (bounded to 15 s).
///
/// # Safety
/// `generation` must be null or a live handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_process_signal_json(
    generation: *const TrailIDeviceGeneration,
    pid: u32,
    signal: u32,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    if pid == 0 || signal == 0 {
        return into_c(rejected("the pid and the signal must be positive"));
    }
    run_json(generation, ToolOp::Signal { pid, signal })
}

/// Uninstalls `bundle`: `{"ok":true,"error":null}` or an error like `trail_idevice_generation_apps_json`. The device
/// sends no answer body on success or failure: confirm by listing the apps. Blocks (bounded to 30 s).
///
/// # Safety
/// `generation` null or live; `bundle` a valid C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_app_uninstall_json(
    generation: *const TrailIDeviceGeneration,
    bundle: *const c_char,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let Some(bundle) = (unsafe { text(bundle) }).filter(|bundle| !bundle.is_empty()) else {
        return into_c(rejected("the bundle identifier is missing"));
    };
    run_json(generation, ToolOp::Uninstall { bundle: bundle.to_string() })
}

/// Fetches the icon of `bundle` rendered at `side` x `side` points (scale 1). On success `*out_data`/`*out_len` hold
/// the PNG (free with `trail_idevice_bytes_free`) and `*out_json` is `{"ok":true,"icon":{"pixelWidth":x,
/// "pixelHeight":x,"isPlaceholder":bool},"error":null}`; on failure `*out_data` is NULL and `*out_json` is an
/// error like `trail_idevice_generation_apps_json`. All outputs stay NULL/0 for a NULL handle. Blocks (bounded to
/// 15 s).
///
/// # Safety
/// `generation` null or live; `bundle` a valid C string; the three outputs valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_app_icon(
    generation: *const TrailIDeviceGeneration,
    bundle: *const c_char,
    side: u32,
    out_data: *mut *mut u8,
    out_len: *mut usize,
    out_json: *mut *mut c_char,
) {
    if out_data.is_null() || out_len.is_null() || out_json.is_null() {
        return;
    }
    unsafe {
        *out_data = std::ptr::null_mut();
        *out_len = 0;
        *out_json = std::ptr::null_mut();
    }
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let Some(bundle) = (unsafe { text(bundle) }).filter(|bundle| !bundle.is_empty()) else {
        write_json(out_json, rejected("the bundle identifier is missing"));
        return;
    };
    if side == 0 || side > 1024 {
        write_json(out_json, rejected("the icon side must be 1...1024"));
        return;
    }
    match call(generation, ToolOp::Icon { bundle: bundle.to_string(), side: side as f32 }) {
        Ok(output) => {
            if let Some(bytes) = output.bytes {
                leak_bytes(bytes, out_data, out_len);
            }
            write_json(out_json, ok_json(output.fields));
        }
        Err(probed) => write_json(out_json, probed_error_json(&probed)),
    }
}

/// Lists a directory of a file domain. `domain`: `appDataContainer` | `appGroupDataContainer` | `temporary` |
/// `systemCrashLogs`; `identifier`: the bundle or group id for the container domains, `""` otherwise; `path` is
/// relative to the domain root. Answers `{"ok":true,"entries":["name",...],"error":null}` or an error like
/// `trail_idevice_generation_apps_json`. Blocks (bounded to 15 s).
///
/// # Safety
/// `generation` null or live; the three strings valid C strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_file_list_json(
    generation: *const TrailIDeviceGeneration,
    domain: *const c_char,
    identifier: *const c_char,
    path: *const c_char,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let (Some(domain), Some(identifier), Some(path)) = (unsafe { text(domain) }, unsafe { text(identifier) }, unsafe { text(path) })
    else {
        return into_c(rejected("the domain, identifier and path must be valid strings"));
    };
    let domain = match parse_domain(domain, identifier) {
        Ok(domain) => domain,
        Err(message) => return into_c(rejected(message)),
    };
    run_json(generation, ToolOp::FileList { domain, identifier: identifier.to_string(), path: path.to_string() })
}

/// Copies one file of a file domain to `dest_path` on the Mac (through a private `.part` file, 0600, created
/// exclusively without following symlinks and renamed on success). The vendor reads the whole file into memory, so
/// `max_bytes` (at least 1) is enforced on the length the device announces, before anything is allocated: a larger
/// file fails with kind `other` and leaves no file. Arguments as `trail_idevice_generation_file_list_json`. ABI 16.
/// `*out_json` is
/// `{"ok":true,"pulled":{"bytes":n},"error":null}` or an error like `trail_idevice_generation_apps_json`. Blocks
/// (bounded to 120 s). `*out_json` stays NULL for a NULL handle.
///
/// # Safety
/// `generation` null or live; the four strings valid C strings; `out_json` a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_file_pull(
    generation: *const TrailIDeviceGeneration,
    domain: *const c_char,
    identifier: *const c_char,
    path: *const c_char,
    dest_path: *const c_char,
    max_bytes: u64,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    if max_bytes == 0 {
        write_json(out_json, rejected("max_bytes must be at least 1"));
        return;
    }
    let (Some(domain), Some(identifier), Some(path), Some(destination)) = (
        unsafe { text(domain) },
        unsafe { text(identifier) },
        unsafe { text(path) },
        unsafe { text(dest_path) }.filter(|destination| !destination.is_empty()),
    ) else {
        write_json(out_json, rejected("the domain, identifier, path and destination must be valid strings"));
        return;
    };
    let domain = match parse_domain(domain, identifier) {
        Ok(domain) => domain,
        Err(message) => {
            write_json(out_json, rejected(message));
            return;
        }
    };
    let op = ToolOp::FilePull {
        domain,
        identifier: identifier.to_string(),
        path: path.to_string(),
        destination: destination.to_string(),
        max_bytes,
    };
    write_json(
        out_json,
        match call(generation, op) {
            Ok(output) => ok_json(output.fields),
            Err(probed) => probed_error_json(&probed),
        },
    );
}

/// Generic CoreDevice invocation on RSD service `service`. `feature` and/or `action` (NULL when absent, at least
/// one): both = feature with an action identifier, only `feature` = a feature, only `action` = an action without a
/// feature (the configuration service). `input_plist`/`input_len`: the input dictionary as an XML or binary plist
/// (NULL/0 = empty); dates, UIDs and integers beyond Int64 are `rejected` (the XPC conversion cannot carry them).
/// On success `*out_plist`/`*out_len` hold the `CoreDevice.output` as a binary plist (free with
/// `trail_idevice_bytes_free`) and `*out_json` is `{"ok":true,"error":null}`; on failure `*out_plist` is NULL and
/// `*out_json` is `{"ok":false,"error":{"kind":"unavailable|refused|timeout|unsupported|rejected|other",
/// "message":"..."}}`. Blocks (bounded to 20 s). All outputs stay NULL/0 for a NULL handle.
///
/// # Safety
/// `generation` null or live; `service` a valid C string; `feature`/`action` null or valid C strings;
/// `input_plist` null or `input_len` readable bytes; the three outputs valid pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_coredevice_invoke(
    generation: *const TrailIDeviceGeneration,
    service: *const c_char,
    feature: *const c_char,
    action: *const c_char,
    input_plist: *const u8,
    input_len: usize,
    out_plist: *mut *mut u8,
    out_len: *mut usize,
    out_json: *mut *mut c_char,
) {
    if out_plist.is_null() || out_len.is_null() || out_json.is_null() {
        return;
    }
    unsafe {
        *out_plist = std::ptr::null_mut();
        *out_len = 0;
        *out_json = std::ptr::null_mut();
    }
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return;
    };
    let Some(service) = (unsafe { text(service) }).filter(|service| !service.is_empty()) else {
        write_json(out_json, rejected("the service name is missing"));
        return;
    };
    let feature = unsafe { text(feature) }.filter(|feature| !feature.is_empty()).map(str::to_string);
    let action = unsafe { text(action) }.filter(|action| !action.is_empty()).map(str::to_string);
    if feature.is_none() && action.is_none() {
        write_json(out_json, rejected("a feature or an action is required"));
        return;
    }
    let input = if input_plist.is_null() { &[][..] } else { unsafe { std::slice::from_raw_parts(input_plist, input_len) } };
    let input = match parse_input(input) {
        Ok(input) => input,
        Err(message) => {
            write_json(out_json, rejected(message));
            return;
        }
    };
    match call(generation, ToolOp::Invoke { service: service.to_string(), feature, action, input }) {
        Ok(output) => {
            if let Some(bytes) = output.bytes {
                leak_bytes(bytes, out_plist, out_len);
            }
            write_json(out_json, ok_json(output.fields));
        }
        Err(probed) => write_json(out_json, probed_error_json(&probed)),
    }
}

/// Opaque handle the daemon holds for one event channel of a generation.
pub struct TrailIDeviceChannel {
    id: u64,
    shared: Arc<ChannelShared>,
    requests: mpsc::WeakUnboundedSender<Request>,
    /// For a channel that leaves something on in the device: its task turns it off before it ends.
    stop: Option<mpsc::UnboundedSender<StopReply>>,
}

impl TrailIDeviceChannel {
    pub(crate) fn new(
        id: u64,
        shared: Arc<ChannelShared>,
        requests: mpsc::WeakUnboundedSender<Request>,
    ) -> Self {
        Self { id, shared, requests, stop: None }
    }

    pub(crate) fn stop_with(&mut self, stop: mpsc::UnboundedSender<StopReply>) {
        self.stop = Some(stop);
    }

    /// Waits for the device to turn off what the channel had turned on. The task answers within its own budget, and
    /// one that is gone could not turn anything off.
    fn stop(&self) -> Result<(), Failure> {
        let Some(stop) = &self.stop else { return Ok(()) };
        let ended = || ("unavailable", "the channel ended before the device confirmed its stop".to_string());
        let (reply, answer) = oneshot::channel();
        stop.send(reply).map_err(|_| ended())?;
        answer.blocking_recv().map_err(|_| ended())?
    }
}

/// Opens a generic streaming invocation of `feature` on RSD service `service` (input as for
/// `trail_idevice_generation_coredevice_invoke`) and delivers its events to `callback` as JSON, on the generation
/// thread: `{"kind":"element","value":<the element as JSON; data as base64, dates as text>}` for each element the
/// device pushes, and a last `{"kind":"ended","error":null|{"kind":"unavailable|refused|other","message":"..."}}`
/// when the stream finished or failed. `callback` must not block, must not call back into the library, and is
/// never called after `trail_idevice_channel_close` (or the generation's close) returns, nor after a failed open
/// returns. `*out_json` is `{"ok":true,"error":null}` or an error as for `coredevice_invoke`. Returns the handle,
/// or NULL on failure (invalid arguments included; `*out_json` is left NULL only for a NULL handle or output).
/// Blocks (bounded to ~10 s). `context` must stay valid until `trail_idevice_channel_close` returns, or until this
/// call returns NULL.
///
/// # Safety
/// `generation` null or live; `service`/`feature` valid C strings; `input_plist` null or `input_len` readable
/// bytes; `out_json` a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_coredevice_stream_open(
    generation: *const TrailIDeviceGeneration,
    service: *const c_char,
    feature: *const c_char,
    input_plist: *const u8,
    input_len: usize,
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
    let (Some(service), Some(feature)) = (
        unsafe { text(service) }.filter(|service| !service.is_empty()),
        unsafe { text(feature) }.filter(|feature| !feature.is_empty()),
    ) else {
        return fail(("rejected", "the service and feature names are required".to_string()));
    };
    let input = if input_plist.is_null() { &[][..] } else { unsafe { std::slice::from_raw_parts(input_plist, input_len) } };
    let input = match parse_input(input) {
        Ok(input) => input,
        Err(message) => return fail(("rejected", message)),
    };
    let Some(requests) = generation.weak_requests() else {
        return fail(("unavailable", "the generation is closed".to_string()));
    };
    let shared = Arc::new(ChannelShared { closed: AtomicBool::new(false) });
    let (reply, answer) = oneshot::channel();
    let command = ToolsCommand::OpenChannel {
        service: service.to_string(),
        feature: feature.to_string(),
        input,
        sink: ChannelSink { callback, context },
        shared: shared.clone(),
        reply,
    };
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

/// Ends a channel: no callback of it runs after this returns. Frees the handle (do not close twice). `*out_json`
/// is `{"ok":true,"error":null}`; closing after the generation ended is still `ok` (the channel ended with it), except
/// for an HTTP recording, which answers an error unless the device confirmed that it stopped. Blocks until the generation thread acknowledged. NULL is a no-op.
///
/// # Safety
/// `channel` must be null or a handle from a `*_open` of this library not closed yet; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_channel_close(channel: *mut TrailIDeviceChannel, out_json: *mut *mut c_char) {
    if !out_json.is_null() {
        unsafe { *out_json = std::ptr::null_mut() };
    }
    if channel.is_null() {
        return;
    }
    let channel = unsafe { Box::from_raw(channel) };
    // Set first: a callback about to run on the generation thread sees it and stays silent.
    channel.shared.closed.store(true, Ordering::Release);
    let stopped = channel.stop();
    if let Some(requests) = channel.requests.upgrade() {
        let (reply, answer) = oneshot::channel();
        if requests.send(Request::Tools(ToolsCommand::CloseChannel { id: channel.id, reply })).is_ok() {
            // An actor that ended answers by dropping the reply: its tasks are gone either way.
            let _ = answer.blocking_recv();
        }
    }
    write_json(out_json, stopped.map_or_else(|failure| error_json(&failure), |()| ok_json(json!({}))));
}

#[cfg(test)]
mod tests {
    use super::*;
    use idevice::xpc::XPCObject;

    const INPUT_XML: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>name</key><string>com.example.app</string>
  <key>count</key><integer>3</integer>
  <key>flag</key><true/>
  <key>ratio</key><real>0.5</real>
  <key>blob</key><data>TWFu</data>
  <key>list</key><array><string>a</string><integer>-1</integer></array>
  <key>nested</key><dict><key>x</key><false/></dict>
</dict></plist>"#;

    #[test]
    fn input_plist_round_trips_through_xpc_and_back() {
        let input = parse_input(INPUT_XML.as_bytes()).expect("a plist dictionary");
        assert_eq!(input.len(), 7);
        let xpc = XPCObject::from(plist::Value::Dictionary(input.clone()));
        let back = xpc.to_dictionary().expect("an XPC dictionary").into_iter().fold(
            plist::Dictionary::new(),
            |mut dictionary, (key, value)| {
                dictionary.insert(key, value.to_plist());
                dictionary
            },
        );
        assert_eq!(back, input);
    }

    #[test]
    fn binary_and_xml_inputs_parse_alike_and_empty_input_is_empty() {
        let input = parse_input(INPUT_XML.as_bytes()).unwrap();
        let mut binary = Vec::new();
        plist::to_writer_binary(&mut binary, &plist::Value::Dictionary(input.clone())).unwrap();
        assert_eq!(parse_input(&binary).unwrap(), input);
        assert!(parse_input(&[]).unwrap().is_empty());
        assert!(parse_input(b"not a plist").is_err());
    }

    #[test]
    fn input_that_the_xpc_conversion_would_panic_on_is_refused() {
        let date = plist::Value::Date(plist::Date::from(std::time::SystemTime::UNIX_EPOCH));
        let mut dictionary = plist::Dictionary::new();
        dictionary.insert("when".into(), date);
        let mut bytes = Vec::new();
        plist::to_writer_binary(&mut bytes, &plist::Value::Dictionary(dictionary)).unwrap();
        assert!(parse_input(&bytes).unwrap_err().contains("date"));

        let mut huge = plist::Dictionary::new();
        huge.insert("n".into(), plist::Value::Integer(u64::MAX.into()));
        let mut bytes = Vec::new();
        plist::to_writer_binary(&mut bytes, &plist::Value::Dictionary(huge)).unwrap();
        assert!(parse_input(&bytes).unwrap_err().contains("Int64"));

        let mut array = Vec::new();
        plist::to_writer_binary(&mut array, &plist::Value::Array(vec![])).unwrap();
        assert!(parse_input(&array).unwrap_err().contains("dictionary"));
    }

    #[test]
    fn plist_values_become_json() {
        let input = parse_input(INPUT_XML.as_bytes()).unwrap();
        let json = plist_json(&plist::Value::Dictionary(input)).unwrap();
        assert_eq!(json["name"], "com.example.app");
        assert_eq!(json["count"], 3);
        assert_eq!(json["flag"], true);
        assert_eq!(json["ratio"], 0.5);
        assert_eq!(json["blob"], "TWFu");
        assert_eq!(json["list"], json!(["a", -1]));
        assert_eq!(json["nested"]["x"], false);
        assert_eq!(plist_json(&plist::Value::Real(f64::NAN)), Ok(Json::Null));
    }

    #[test]
    fn plist_nesting_beyond_the_limit_is_refused_with_a_typed_error() {
        let nest = |levels: usize| {
            let mut value = plist::Value::String("leaf".to_string());
            for _ in 0..levels {
                value = plist::Value::Array(vec![value]);
            }
            value
        };
        assert!(plist_json(&nest(MAX_PLIST_DEPTH)).is_ok());
        assert_eq!(plist_json(&nest(MAX_PLIST_DEPTH + 1)), Err(PlistTooDeep));
        let mut dictionary = plist::Dictionary::new();
        dictionary.insert("deep".to_string(), nest(MAX_PLIST_DEPTH));
        assert_eq!(plist_json(&plist::Value::Dictionary(dictionary)), Err(PlistTooDeep));
        assert_eq!(PlistTooDeep.failure().0, "other");
    }

    #[test]
    fn base64_pads_like_the_standard_alphabet() {
        assert_eq!(base64(b""), "");
        assert_eq!(base64(b"M"), "TQ==");
        assert_eq!(base64(b"Ma"), "TWE=");
        assert_eq!(base64(b"Man"), "TWFu");
        assert_eq!(base64(&[0xff, 0xfe, 0xfd, 0xfc]), "//79/A==");
    }

    #[test]
    fn failures_are_classified_by_what_the_device_did() {
        assert_eq!(failure(&IdeviceError::ServiceNotFound).0, "unsupported");
        let refused: IdeviceError = CoreDeviceError::DeviceError("no".into()).into();
        assert_eq!(failure(&refused), ("refused", "no".to_string()));
        let unreadable: IdeviceError = CoreDeviceError::MissingField("x").into();
        assert_eq!(failure(&unreadable).0, "other");
        assert_eq!(failure(&IdeviceError::UnexpectedResponse("x".into())).0, "other");
        assert_eq!(failure(&IdeviceError::DeviceNotFound).0, "unavailable");
    }

    #[test]
    fn replies_carry_ok_and_error_beside_their_fields() {
        let ok: Json = serde_json::from_str(&ok_json(json!({"entries": ["a"]}))).unwrap();
        assert_eq!(ok, json!({"ok": true, "error": null, "entries": ["a"]}));
        let error: Json = serde_json::from_str(&error_json(&("refused", "no \"way\"".to_string()))).unwrap();
        assert_eq!(error, json!({"ok": false, "error": {"kind": "refused", "message": "no \"way\""}}));
    }

    #[test]
    fn a_probed_failure_carries_the_tunnel_state() {
        let alive = Probed { failure: ("timeout", "list apps timed out".to_string()), tunnel: Some(Tunnel::Alive) };
        let error: Json = serde_json::from_str(&probed_error_json(&alive)).unwrap();
        assert_eq!(
            error,
            json!({"ok": false, "error": {"kind": "timeout", "message": "list apps timed out", "tunnel": "alive"}})
        );
        let lost = Probed { failure: tunnel_closed(), tunnel: Some(Tunnel::Lost) };
        let error: Json = serde_json::from_str(&probed_error_json(&lost)).unwrap();
        assert_eq!(error["error"]["tunnel"], "lost");
        assert_eq!(error["error"]["kind"], "unavailable");
    }

    #[test]
    fn an_unprobed_failure_has_no_tunnel_field() {
        let probed = Probed::from(("refused", "no".to_string()));
        assert_eq!(probed.tunnel, None);
        let error: Json = serde_json::from_str(&probed_error_json(&probed)).unwrap();
        assert_eq!(error, json!({"ok": false, "error": {"kind": "refused", "message": "no"}}));
    }

    #[test]
    fn only_dropped_links_are_probed() {
        assert!(drops_link(&("timeout", String::new())));
        assert!(drops_link(&("unavailable", String::new())));
        for kind in ["refused", "unsupported", "other", "rejected"] {
            assert!(!drops_link(&(kind, String::new())), "{kind}");
        }
    }

    #[test]
    fn launch_arguments_and_environment_parse_from_json() {
        assert_eq!(parse_arguments(None).unwrap(), Vec::<String>::new());
        assert_eq!(parse_arguments(Some(r#"["-a","b c"]"#)).unwrap(), vec!["-a", "b c"]);
        assert!(parse_arguments(Some(r#"{"a":1}"#)).is_err());
        assert!(parse_environment(Some("")).unwrap().is_none());
        let environment = parse_environment(Some(r#"{"B":"2","A":"1"}"#)).unwrap().unwrap();
        assert_eq!(environment.get("A"), Some(&plist::Value::String("1".into())));
        assert!(parse_environment(Some(r#"{"A":1}"#)).is_err());
    }

    #[test]
    fn container_domains_need_an_identifier() {
        assert_eq!(parse_domain("systemCrashLogs", "").unwrap(), Domain::SystemCrashLogs);
        assert_eq!(parse_domain("temporary", "").unwrap(), Domain::Temporary);
        assert_eq!(parse_domain("appDataContainer", "com.example.app").unwrap(), Domain::AppDataContainer);
        assert!(parse_domain("appDataContainer", "").is_err());
        assert!(parse_domain("appGroupDataContainer", "").is_err());
        assert!(parse_domain("nowhere", "x").is_err());
    }

    #[test]
    fn a_closed_channel_stays_silent() {
        unsafe extern "C" fn count(context: *mut c_void, event: *const c_char) {
            assert!(!event.is_null());
            unsafe { (*context.cast::<std::sync::atomic::AtomicUsize>()).fetch_add(1, Ordering::SeqCst) };
        }
        let counter = std::sync::atomic::AtomicUsize::new(0);
        let sink = ChannelSink { callback: Some(count), context: std::ptr::from_ref(&counter).cast_mut().cast() };
        let shared = ChannelShared { closed: AtomicBool::new(false) };
        assert!(sink.deliver(&shared, &json!({"kind": "element", "value": 1})));
        shared.closed.store(true, Ordering::Release);
        assert!(!sink.deliver(&shared, &json!({"kind": "ended", "error": null})));
        assert_eq!(counter.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn stalled_domain_does_not_block_other_domains_or_tunnel_lost() {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
        runtime.block_on(tokio::task::LocalSet::new().run_until(async {
            let (tx, rx) = mpsc::unbounded_channel::<ToolsMsg>();
            let lost = Arc::new(AtomicBool::new(false));
            let channels = Arc::new(StdMutex::new(ChannelTable::new()));
            let apps_slot: ServiceSlot<usize> = Arc::new(Mutex::new(Some(1)));
            let config_slot: ServiceSlot<usize> = Arc::new(Mutex::new(Some(2)));

            let apps_started = Arc::new(tokio::sync::Notify::new());
            let apps_release = Arc::new(tokio::sync::Notify::new());
            let same_domain_order = Arc::new(StdMutex::new(Vec::<&'static str>::new()));

            let actor = tokio::task::spawn_local({
                let lost = lost.clone();
                let channels = channels.clone();
                let apps_slot = apps_slot.clone();
                let config_slot = config_slot.clone();
                let apps_started = apps_started.clone();
                let apps_release = apps_release.clone();
                let same_domain_order = same_domain_order.clone();
                async move {
                    run_tools_loop(rx, lost.clone(), channels, move |command, inflight| {
                        let ToolsCommand::Call { op, reply } = command else { return };
                        if lost.load(Ordering::Acquire) {
                            let _ = reply.send(Err(Probed { failure: tunnel_closed(), tunnel: Some(Tunnel::Lost) }));
                            return;
                        }
                        let apps_slot = apps_slot.clone();
                        let config_slot = config_slot.clone();
                        let apps_started = apps_started.clone();
                        let apps_release = apps_release.clone();
                        let same_domain_order = same_domain_order.clone();
                        inflight.spawn_local(async move {
                            let result = match op {
                                ToolOp::Apps { .. } => {
                                    let mut guard = apps_slot.lock().await;
                                    let client = guard.take().unwrap();
                                    same_domain_order.lock().unwrap().push("apps-enter");
                                    apps_started.notify_one();
                                    apps_release.notified().await;
                                    *guard = Some(client);
                                    same_domain_order.lock().unwrap().push("apps-exit");
                                    Ok(ToolOutput::fields(json!({"apps": []})))
                                }
                                ToolOp::Processes => {
                                    let mut guard = apps_slot.lock().await;
                                    let client = guard.take().unwrap();
                                    same_domain_order.lock().unwrap().push("processes");
                                    *guard = Some(client);
                                    Ok(ToolOutput::fields(json!({"processes": []})))
                                }
                                ToolOp::Invoke { .. } => {
                                    let mut guard = config_slot.lock().await;
                                    let client = guard.take().unwrap();
                                    *guard = Some(client);
                                    Ok(ToolOutput::fields(json!({"voiceover": true})))
                                }
                                _ => Ok(ToolOutput::fields(json!({}))),
                            };
                            let _ = reply.send(result);
                        });
                    })
                    .await;
                }
            });

            // 1. Hang appservice on `Apps`.
            let (apps_reply, apps_rx) = oneshot::channel();
            tx.send(ToolsMsg::Command(ToolsCommand::Call { op: ToolOp::Apps { include_hidden: false }, reply: apps_reply }))
                .unwrap();
            apps_started.notified().await;

            // 2. Same-domain call (`Processes`) queues on `apps_slot` without blocking the actor loop.
            let (proc_reply, mut proc_rx) = oneshot::channel();
            tx.send(ToolsMsg::Command(ToolsCommand::Call { op: ToolOp::Processes, reply: proc_reply })).unwrap();

            // 3. Different-domain call (`Invoke` on configuration) finishes immediately while `Apps` is still hung.
            let (cfg_reply, cfg_rx) = oneshot::channel();
            tx.send(ToolsMsg::Command(ToolsCommand::Call {
                op: ToolOp::Invoke {
                    service: "com.apple.coredevice.configuration".into(),
                    feature: None,
                    action: Some("read".into()),
                    input: plist::Dictionary::new(),
                },
                reply: cfg_reply,
            }))
            .unwrap();
            let cfg_out = tokio::time::timeout(Duration::from_millis(200), cfg_rx)
                .await
                .expect("config call must not be head-of-line blocked by appservice")
                .unwrap()
                .unwrap();
            assert_eq!(cfg_out.fields["voiceover"], true);
            assert!(proc_rx.try_recv().is_err(), "same-domain call stays serialized behind Apps");

            // 4. Unblock `Apps`; `Processes` then runs after `Apps` releases the slot.
            apps_release.notify_one();
            assert!(tokio::time::timeout(Duration::from_millis(200), apps_rx).await.unwrap().unwrap().is_ok());
            assert!(tokio::time::timeout(Duration::from_millis(200), proc_rx).await.unwrap().unwrap().is_ok());
            assert_eq!(*same_domain_order.lock().unwrap(), vec!["apps-enter", "apps-exit", "processes"]);

            // 5. `TunnelLost` takes effect immediately for subsequent calls.
            tx.send(ToolsMsg::TunnelLost).unwrap();
            let (after_lost_reply, after_lost_rx) = oneshot::channel();
            tx.send(ToolsMsg::Command(ToolsCommand::Call { op: ToolOp::ConfigRead, reply: after_lost_reply }))
                .unwrap();
            let err = tokio::time::timeout(Duration::from_millis(200), after_lost_rx).await.unwrap().unwrap().err().unwrap();
            assert_eq!(err.tunnel, Some(Tunnel::Lost));
            assert_eq!(err.failure.0, "unavailable");

            drop(tx);
            tokio::time::timeout(Duration::from_millis(200), actor).await.unwrap().unwrap();
        }));
    }

    #[test]
    fn channel_table_aborts_open_channels_and_rejects_late_registrations_on_shutdown() {
        let runtime = tokio::runtime::Builder::new_current_thread().enable_time().build().unwrap();
        runtime.block_on(tokio::task::LocalSet::new().run_until(async {
            let (tx, rx) = mpsc::unbounded_channel::<ToolsMsg>();
            let lost = Arc::new(AtomicBool::new(false));
            let channels = Arc::new(StdMutex::new(ChannelTable::new()));
            let dropped = Arc::new(AtomicBool::new(false));

            struct DropFlag(Arc<AtomicBool>);
            impl Drop for DropFlag {
                fn drop(&mut self) {
                    self.0.store(true, Ordering::SeqCst);
                }
            }

            let flag = DropFlag(dropped.clone());
            let task = tokio::spawn(async move {
                let _flag = flag;
                std::future::pending::<()>().await;
            });
            let id = channels.lock().unwrap().register(task).unwrap();
            assert_eq!(id, 1);

            let actor = tokio::task::spawn_local(run_tools_loop(rx, lost, channels.clone(), |_, _| {}));
            drop(tx);
            tokio::time::timeout(Duration::from_millis(200), actor).await.unwrap().unwrap();
            assert!(dropped.load(Ordering::SeqCst), "open channel must be aborted and awaited on shutdown");

            let late = tokio::spawn(std::future::pending::<()>());
            let rejected = channels.lock().unwrap().register(late);
            assert!(rejected.is_err());
            if let Err(task) = rejected {
                task.abort();
                let _ = task.await;
            }
        }));
    }
}
