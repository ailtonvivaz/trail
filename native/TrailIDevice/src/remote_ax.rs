//! Raw byte channel to the phone's `remoteAXService` (accessibility audit, X-1): connects the RSD service in a task
//! of the generation's runtime and pumps bytes both ways. Mechanism only; DTX, NSKeyedArchive and AXP are the daemon's
//!. The service name is fixed here: the daemon cannot ask for another service through this channel.
//!
//! Callbacks run on the generation thread and never block: the reader forwards each block it read, the write
//! queue is bounded (1 MiB, full = `backpressure`) and drained by the pump. After `trail_idevice_byte_channel_close`
//! starts, no callback runs. Payload bytes are never logged (they carry the screen's labels).

use std::collections::VecDeque;
use std::ffi::{c_char, c_void};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;

use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use idevice::{IdeviceError, ReadWrite, RsdService};
use serde_json::json;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{Notify, mpsc, oneshot};
use tokio::task::JoinSet;
use tokio::time::{Instant, timeout_at};

use crate::generation::{EventSink, Failure, Request, TrailIDeviceGeneration, submit};
use crate::tools::write_json;
use crate::tools_channel::connect_service;

/// The only service this channel reaches.
pub(crate) const SERVICE: &str = "com.apple.accessibility.axAuditDaemon.remoteAXService";

/// Largest backlog of bytes waiting for the phone.
pub(crate) const WRITE_QUEUE_LIMIT: usize = 1024 * 1024;
/// Size of one read from the phone (one callback per read at most).
const READ_BLOCK: usize = 64 * 1024;
/// Longest `close` waits for the pump to end.
const CLOSE_WAIT: Duration = Duration::from_secs(5);

/// Kinds of `TrailIDeviceByteCallback`.
pub const BYTE_EVENT_DATA: i32 = 1;
pub const BYTE_EVENT_ENDED: i32 = 2;
pub const BYTE_EVENT_ISSUE: i32 = 3;

/// Called on the generation thread: `kind` DATA (1, `bytes` is a block the phone sent), ENDED (2, the peer closed or
/// the link broke; last event, no bytes) or ISSUE (3, `bytes` is UTF-8 text for the debug log, no NUL). `bytes` is
/// valid only during the call. Must not block and must not call back into the library. No call after
/// `trail_idevice_byte_channel_close` has started, nor after a failed open returns.
pub type TrailIDeviceByteCallback =
    Option<unsafe extern "C" fn(context: *mut c_void, kind: i32, bytes: *const u8, len: usize)>;

/// The callback and its context, moved to the pump task. The context is the caller's: it stays valid until
/// `trail_idevice_byte_channel_close` returns (or until a failed open returns).
#[derive(Clone, Copy)]
pub(crate) struct ByteSink {
    callback: TrailIDeviceByteCallback,
    context: *mut c_void,
}

// SAFETY: the context is only handed back to the callback; the caller keeps it alive and thread-safe until close
// returns (documented on the C ABI).
unsafe impl Send for ByteSink {}
unsafe impl Sync for ByteSink {}

impl ByteSink {
    pub(crate) fn new(callback: TrailIDeviceByteCallback, context: *mut c_void) -> Self {
        Self { callback, context }
    }

    fn emit(&self, shared: &ByteShared, kind: i32, bytes: &[u8]) {
        if shared.closed.load(Ordering::Acquire) {
            return;
        }
        if let Some(callback) = self.callback {
            unsafe { callback(self.context, kind, bytes.as_ptr(), bytes.len()) };
        }
    }
}

/// Why `ByteShared::write` refused.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum WriteRefusal {
    Closed,
    Backpressure,
    TooLarge,
}

#[derive(Default)]
struct Queue {
    blocks: VecDeque<Vec<u8>>,
    queued: usize,
}

/// State shared between the caller-facing handle and the pump task.
pub(crate) struct ByteShared {
    closed: AtomicBool,
    queue: Mutex<Queue>,
    wake_writer: Notify,
    stop: Notify,
    done: Mutex<bool>,
    done_changed: Condvar,
}

impl ByteShared {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            closed: AtomicBool::new(false),
            queue: Mutex::new(Queue::default()),
            wake_writer: Notify::new(),
            stop: Notify::new(),
            done: Mutex::new(false),
            done_changed: Condvar::new(),
        })
    }

    /// Queues `bytes` for the phone; never blocks.
    pub(crate) fn write(&self, bytes: &[u8]) -> Result<(), WriteRefusal> {
        if self.closed.load(Ordering::Acquire) {
            return Err(WriteRefusal::Closed);
        }
        if bytes.len() > WRITE_QUEUE_LIMIT {
            return Err(WriteRefusal::TooLarge);
        }
        {
            let mut queue = self.queue.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
            if queue.queued + bytes.len() > WRITE_QUEUE_LIMIT {
                return Err(WriteRefusal::Backpressure);
            }
            queue.queued += bytes.len();
            queue.blocks.push_back(bytes.to_vec());
        }
        self.wake_writer.notify_one();
        Ok(())
    }

    fn take_queued(&self) -> Vec<Vec<u8>> {
        let mut queue = self.queue.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        queue.queued = 0;
        queue.blocks.drain(..).collect()
    }

    /// Asks the pump to stop; idempotent.
    fn request_close(&self) {
        self.closed.store(true, Ordering::Release);
        self.stop.notify_one();
    }

    fn mark_done(&self) {
        let mut done = self.done.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        *done = true;
        self.done_changed.notify_all();
    }

    /// Waits until the pump task ended (or was dropped); returns whether it did within `limit`.
    fn wait_done(&self, limit: Duration) -> bool {
        let done = self.done.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let (done, _) = self
            .done_changed
            .wait_timeout_while(done, limit, |done| !*done)
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        *done
    }
}

/// Marks the channel done when the pump task ends, is aborted or never starts.
struct DoneGuard(Arc<ByteShared>);

impl Drop for DoneGuard {
    fn drop(&mut self) {
        self.0.mark_done();
    }
}

/// The byte pump over any duplex stream: forwards each block read as DATA, drains the write queue into the stream,
/// and ends with ENDED (peer closed or link broke; a failure says why in an ISSUE first) unless closed first.
pub(crate) async fn pump<S: AsyncRead + AsyncWrite + Send + Unpin>(stream: S, shared: &ByteShared, sink: ByteSink) {
    let (mut reader, mut writer) = tokio::io::split(stream);
    let read_side = async {
        let mut block = vec![0u8; READ_BLOCK];
        loop {
            match reader.read(&mut block).await {
                Ok(0) => return None,
                Ok(count) => sink.emit(shared, BYTE_EVENT_DATA, &block[..count]),
                Err(error) => return Some(format!("remote AX read failed: {error}")),
            }
        }
    };
    let write_side = async {
        loop {
            let blocks = shared.take_queued();
            if blocks.is_empty() {
                shared.wake_writer.notified().await;
                continue;
            }
            for block in blocks {
                if let Err(error) = writer.write_all(&block).await {
                    return format!("remote AX write failed: {error}");
                }
            }
            if let Err(error) = writer.flush().await {
                return format!("remote AX flush failed: {error}");
            }
        }
    };
    tokio::select! {
        cause = read_side => {
            if let Some(cause) = cause {
                sink.emit(shared, BYTE_EVENT_ISSUE, cause.as_bytes());
            }
            sink.emit(shared, BYTE_EVENT_ENDED, &[]);
        }
        cause = write_side => {
            sink.emit(shared, BYTE_EVENT_ISSUE, cause.as_bytes());
            sink.emit(shared, BYTE_EVENT_ENDED, &[]);
        }
        () = shared.stop.notified() => {}
    }
}

struct RemoteAxStream(Box<dyn ReadWrite>);

impl RsdService for RemoteAxStream {
    fn rsd_service_name() -> std::borrow::Cow<'static, str> {
        SERVICE.into()
    }

    async fn from_stream(stream: Box<dyn ReadWrite>) -> Result<Self, IdeviceError> {
        Ok(Self(stream))
    }
}

/// Opens one channel; sent through the generation's request queue, served by `RemoteAxHost`.
pub(crate) struct OpenCommand {
    sink: ByteSink,
    shared: Arc<ByteShared>,
    deadline: Instant,
    reply: oneshot::Sender<Result<(), Failure>>,
}

impl OpenCommand {
    /// Refuses the open (the tunnel is gone).
    pub(crate) fn refuse(self, failure: Failure) {
        let _ = self.reply.send(Err(failure));
    }
}

/// Runs the pump tasks of this generation's channels on the generation thread. Dropping it (the generation ends)
/// aborts them, which marks their channels done.
pub(crate) struct RemoteAxHost {
    adapter: AdapterHandle,
    handshake: RsdHandshake,
    events: EventSink,
    tasks: JoinSet<()>,
}

impl RemoteAxHost {
    pub(crate) fn new(adapter: AdapterHandle, handshake: RsdHandshake, events: EventSink) -> Self {
        Self { adapter, handshake, events, tasks: JoinSet::new() }
    }

    pub(crate) fn open(&mut self, command: OpenCommand) {
        // Reap finished channels so the set does not grow.
        while self.tasks.try_join_next().is_some() {}
        let OpenCommand { sink, shared, deadline, reply } = command;
        if !self.handshake.services.contains_key(SERVICE) {
            let _ = reply.send(Err(("service_unavailable", "the device does not offer the remote AX service".into())));
            return;
        }
        let mut adapter = self.adapter.clone();
        let mut handshake = self.handshake.clone();
        let events = self.events;
        self.tasks.spawn(async move {
            let _done = DoneGuard(shared.clone());
            let connection = connect_service::<RemoteAxStream>(&mut adapter, &mut handshake, "remoteAXService");
            let stream = match timeout_at(deadline, connection).await {
                Ok(Ok(stream)) => stream,
                Err(_) => {
                    let _ = reply.send(Err(("timeout", "the remote AX connection deadline elapsed".into())));
                    return;
                }
                Ok(Err(failure)) => {
                    let failure = if failure.0 == "unsupported" {
                        ("service_unavailable", failure.1)
                    } else {
                        failure
                    };
                    let _ = reply.send(Err(failure));
                    return;
                }
            };
            if reply.send(Ok(())).is_err() {
                events.issue("remote AX open was abandoned before it connected".to_string());
                return;
            }
            pump(stream.0, &shared, sink).await;
        });
    }
}

/// Opaque handle the daemon holds for one remote-AX byte channel.
pub struct TrailIDeviceByteChannel {
    shared: Arc<ByteShared>,
    // Keeps the generation thread's request queue from being kept alive by this handle.
    _requests: mpsc::WeakUnboundedSender<Request>,
}

/// Failure body of the byte channel: `{"code":"service_unavailable|backpressure|closed|unavailable|timeout|...",
/// "message":"..."}`. The code is stable; the message is for logs.
fn code_json(code: &str, message: &str) -> String {
    json!({"code": code, "message": message}).to_string()
}

/// Connects the phone's remote AX service (`com.apple.accessibility.axAuditDaemon.remoteAXService`, fixed here)
/// through the generation's RSD and returns the byte channel; `callback` receives what the phone sends (see
/// `TrailIDeviceByteCallback`). Blocks until connected or the requested timeout elapses. On failure returns NULL and
/// writes `{"code":"service_unavailable"|"unavailable"|"timeout"|...,"message":"..."}` to `*out_json` (free it with
/// `trail_idevice_string_free`); on success `*out_json` stays NULL. NULL generation: NULL, `*out_json` NULL.
///
/// # Safety
/// `generation` null or live; `out_json` a valid pointer; `context` valid and thread-safe until
/// `trail_idevice_byte_channel_close` returns, or until this returns NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_remote_ax_open(
    generation: *const TrailIDeviceGeneration,
    callback: TrailIDeviceByteCallback,
    context: *mut c_void,
    timeout_ms: u64,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceByteChannel {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let fail = |code: &str, message: &str| {
        write_json(out_json, code_json(code, message));
        std::ptr::null_mut()
    };
    let Some(requests) = generation.weak_requests() else {
        return fail("unavailable", "the generation is closed");
    };
    let shared = ByteShared::new();
    let (reply, answer) = oneshot::channel();
    let command = OpenCommand {
        sink: ByteSink::new(callback, context),
        shared: shared.clone(),
        deadline: Instant::now() + Duration::from_millis(timeout_ms.clamp(1, 60_000)),
        reply,
    };
    if let Err(failure) = submit(generation, Request::RemoteAx(command)) {
        return fail(failure.0, &failure.1);
    }
    match answer.blocking_recv() {
        Ok(Ok(())) => Box::into_raw(Box::new(TrailIDeviceByteChannel { shared, _requests: requests })),
        Ok(Err(failure)) => fail(failure.0, &failure.1),
        Err(_) => fail("unavailable", "the generation thread ended"),
    }
}

/// Queues `len` bytes for the phone. Never blocks. Returns true when queued. On failure returns false and writes
/// `{"code":"backpressure"|"closed"|"too_large","message":"..."}` to `*out_json` (when not NULL; free it with
/// `trail_idevice_string_free`). `backpressure`: the queue (1 MiB) is full; nothing was queued, retry later.
///
/// # Safety
/// `channel` null or live (not closed yet); `bytes` valid for `len` bytes; `out_json` NULL or a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_byte_channel_write(
    channel: *const TrailIDeviceByteChannel,
    bytes: *const u8,
    len: usize,
    out_json: *mut *mut c_char,
) -> bool {
    if !out_json.is_null() {
        unsafe { *out_json = std::ptr::null_mut() };
    }
    let reject = |code: &str, message: &str| {
        write_json(out_json, code_json(code, message));
        false
    };
    let Some(channel) = (unsafe { channel.as_ref() }) else {
        return reject("closed", "no channel");
    };
    let payload: &[u8] = if len == 0 {
        &[]
    } else if bytes.is_null() {
        return reject("closed", "null bytes");
    } else {
        unsafe { std::slice::from_raw_parts(bytes, len) }
    };
    match channel.shared.write(payload) {
        Ok(()) => true,
        Err(WriteRefusal::Closed) => reject("closed", "the channel is closed"),
        Err(WriteRefusal::Backpressure) => reject("backpressure", "the write queue is full"),
        Err(WriteRefusal::TooLarge) => reject("too_large", "the write is larger than the queue"),
    }
}

/// Ends the channel and frees the handle: no callback runs once it starts, and it returns after the pump ended
/// (bounded to 5 s). The handle must not be used afterwards. NULL is a no-op.
///
/// # Safety
/// `channel` null or a handle from `trail_idevice_generation_remote_ax_open` not closed yet, not called from the
/// channel's own callback.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_byte_channel_close(channel: *mut TrailIDeviceByteChannel) {
    if channel.is_null() {
        return;
    }
    let channel = unsafe { Box::from_raw(channel) };
    channel.shared.request_close();
    // A pump that does not end in time is abandoned: it cannot call back (closed flag), and the generation's
    // close aborts it.
    let _ = channel.shared.wait_done(CLOSE_WAIT);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;

    type Log = Mutex<Vec<(i32, Vec<u8>)>>;

    unsafe extern "C" fn record(context: *mut c_void, kind: i32, bytes: *const u8, len: usize) {
        let log = unsafe { &*(context as *const Log) };
        let data = if len == 0 { Vec::new() } else { unsafe { std::slice::from_raw_parts(bytes, len) }.to_vec() };
        log.lock().unwrap().push((kind, data));
    }

    fn sink(log: &Arc<Log>) -> ByteSink {
        ByteSink::new(Some(record), Arc::as_ptr(log) as *mut c_void)
    }

    fn collected(log: &Log, kind: i32) -> Vec<u8> {
        log.lock().unwrap().iter().filter(|(k, _)| *k == kind).flat_map(|(_, d)| d.clone()).collect()
    }

    async fn wait_for(log: &Log, mut ready: impl FnMut(&[(i32, Vec<u8>)]) -> bool) {
        for _ in 0..200 {
            if ready(&log.lock().unwrap()) {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("timed out waiting for events");
    }

    fn echo_server(close_after: Option<usize>) -> std::net::SocketAddr {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        std::thread::spawn(move || {
            let (mut peer, _) = listener.accept().unwrap();
            let mut seen = 0usize;
            let mut block = [0u8; 4096];
            loop {
                match peer.read(&mut block) {
                    Ok(0) | Err(_) => return,
                    Ok(count) => {
                        peer.write_all(&block[..count]).unwrap();
                        seen += count;
                        if close_after.is_some_and(|limit| seen >= limit) {
                            return; // drops the socket: the peer sees EOF
                        }
                    }
                }
            }
        });
        addr
    }

    #[tokio::test]
    async fn writes_reach_the_peer_and_echoes_come_back() {
        let addr = echo_server(None);
        let stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        let log: Arc<Log> = Arc::default();
        let shared = ByteShared::new();
        let task = tokio::spawn({
            let (shared, log) = (shared.clone(), log.clone());
            async move { pump(stream, &shared, sink(&log)).await }
        });
        shared.write(b"hello ").unwrap();
        shared.write(b"world").unwrap();
        wait_for(&log, |events| events.iter().filter(|(k, _)| *k == BYTE_EVENT_DATA).map(|(_, d)| d.len()).sum::<usize>() >= 11).await;
        assert_eq!(collected(&log, BYTE_EVENT_DATA), b"hello world");
        shared.request_close();
        task.await.unwrap();
        // A closed channel is silent and refuses writes.
        assert_eq!(shared.write(b"x"), Err(WriteRefusal::Closed));
        assert!(log.lock().unwrap().iter().all(|(k, _)| *k == BYTE_EVENT_DATA), "no ENDED after a local close");
    }

    #[tokio::test]
    async fn peer_drop_ends_the_channel_once() {
        let addr = echo_server(Some(4));
        let stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        let log: Arc<Log> = Arc::default();
        let shared = ByteShared::new();
        let task = tokio::spawn({
            let (shared, log) = (shared.clone(), log.clone());
            async move { pump(stream, &shared, sink(&log)).await }
        });
        shared.write(b"ping").unwrap();
        wait_for(&log, |events| events.iter().any(|(k, _)| *k == BYTE_EVENT_ENDED)).await;
        task.await.unwrap();
        assert_eq!(collected(&log, BYTE_EVENT_DATA), b"ping");
        let ended = log.lock().unwrap().iter().filter(|(k, _)| *k == BYTE_EVENT_ENDED).count();
        assert_eq!(ended, 1);
        assert_eq!(log.lock().unwrap().last().map(|(k, _)| *k), Some(BYTE_EVENT_ENDED));
    }

    #[test]
    fn full_queue_is_backpressure_and_drains() {
        let shared = ByteShared::new();
        let block = vec![0u8; 400 * 1024];
        shared.write(&block).unwrap();
        shared.write(&block).unwrap();
        assert_eq!(shared.write(&block), Err(WriteRefusal::Backpressure));
        assert_eq!(shared.write(&vec![0u8; WRITE_QUEUE_LIMIT + 1]), Err(WriteRefusal::TooLarge));
        assert_eq!(shared.take_queued().len(), 2);
        shared.write(&block).unwrap();
    }

    #[tokio::test]
    async fn close_waits_for_the_pump_and_is_idempotent_on_the_flag() {
        let (near, _far) = tokio::io::duplex(64);
        let log: Arc<Log> = Arc::default();
        let shared = ByteShared::new();
        let task = tokio::spawn({
            let (shared, log) = (shared.clone(), log.clone());
            async move {
                let _done = DoneGuard(shared.clone());
                pump(near, &shared, sink(&log)).await
            }
        });
        shared.request_close();
        shared.request_close();
        task.await.unwrap();
        assert!(shared.wait_done(Duration::from_secs(1)));
        assert!(log.lock().unwrap().is_empty());
    }
}
