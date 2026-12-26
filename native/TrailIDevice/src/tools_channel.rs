//! Shared plumbing of the T2 tools (location, clipboard, accessibility settings, performance): connecting a
//! typed RSD service inside the tools actor, and the C-ABI side of opening an event channel. Mechanism only; the
//! policy (confirmation, restoring what a tool changed) lives in the daemon.

use std::ffi::{c_char, c_void};
use std::sync::Arc;
use std::time::Duration;

use idevice::RsdService;
use idevice::provider::RsdProvider;
use idevice::rsd::RsdHandshake;
use serde_json::json;
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

use crate::generation::{Failure, Request, TrailIDeviceGeneration, submit};
use crate::tools::{
    ChannelShared, ChannelSink, ToolsCommand, TrailIDeviceChannel, TrailIDeviceChannelCallback, error_json, failure,
    ok_json, write_json,
};

/// Budget of connecting one service (TCP over the tunnel plus its handshake).
pub(crate) const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// Budget of one ordinary request with an answer.
pub(crate) const CALL_TIMEOUT: Duration = Duration::from_secs(15);

/// Aborts a spawned channel task if its open future is cancelled or fails before returning the handle.
pub(crate) struct AbortOnDrop(Option<JoinHandle<()>>);

impl AbortOnDrop {
    pub(crate) fn new(task: JoinHandle<()>) -> Self {
        Self(Some(task))
    }

    pub(crate) fn disarm(mut self) -> JoinHandle<()> {
        self.0.take().expect("AbortOnDrop disarmed twice")
    }
}

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        if let Some(task) = self.0.take() {
            task.abort();
        }
    }
}

/// Connects the typed service `S` through the RSD handshake, bounded by `CONNECT_TIMEOUT`.
pub(crate) async fn connect_service<S: RsdService>(
    adapter: &mut impl RsdProvider,
    rsd: &mut RsdHandshake,
    what: &str,
) -> Result<S, Failure> {
    match tokio::time::timeout(CONNECT_TIMEOUT, S::connect_rsd(adapter, rsd)).await {
        Ok(Ok(client)) => Ok(client),
        Ok(Err(error)) => Err(failure(&error)),
        Err(_) => Err(("timeout", format!("connecting {what} timed out"))),
    }
}

/// Fails an open: writes the error reply and answers the NULL handle.
pub(crate) fn fail_open<T>(out_json: *mut *mut c_char, failure: Failure) -> *mut T {
    write_json(out_json, error_json(&failure));
    std::ptr::null_mut()
}

/// The C-ABI half of every `*_open` that answers a `TrailIDeviceChannel`: submits the command `build` makes from
/// the sink, the shared close flag and the reply, waits for the channel id and wraps it in the handle. Arguments
/// are validated by the caller before this runs.
///
/// # Safety
/// `generation` null or live; `out_json` a valid pointer, already set to NULL by the caller; `context` valid until
/// `trail_idevice_channel_close` returns, or until this returns NULL.
pub(crate) unsafe fn open_event_channel(
    generation: *const TrailIDeviceGeneration,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
    build: impl FnOnce(ChannelSink, Arc<ChannelShared>, oneshot::Sender<Result<u64, Failure>>) -> ToolsCommand,
) -> *mut TrailIDeviceChannel {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let Some(requests) = generation.weak_requests() else {
        return fail_open(out_json, ("unavailable", "the generation is closed".to_string()));
    };
    let shared = Arc::new(ChannelShared::new());
    let (reply, answer) = oneshot::channel();
    let command = build(ChannelSink::new(callback, context), shared.clone(), reply);
    if let Err(failure) = submit(generation, Request::Tools(command)) {
        return fail_open(out_json, failure);
    }
    match answer.blocking_recv() {
        Ok(Ok(id)) => {
            write_json(out_json, ok_json(json!({})));
            Box::into_raw(Box::new(TrailIDeviceChannel::new(id, shared, requests)))
        }
        Ok(Err(failure)) => fail_open(out_json, failure),
        Err(_) => fail_open(out_json, ("unavailable", "the generation thread ended".to_string())),
    }
}
