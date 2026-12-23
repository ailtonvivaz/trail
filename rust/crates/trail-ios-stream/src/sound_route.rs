//! The Mac output a simulator plays into. The simulator keeps the route on its own, across its
//! restarts and the daemon's.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::oneshot;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::with_trail_timeout;

use crate::audio_route::{IosSimulatorAudioPort, SYSTEM_DEFAULT};
use crate::native::CoreSimulatorAudioPort;
use crate::stream::{CallbackQueue, media_queue};

const REQUEST_TIMEOUT: Duration = Duration::from_secs(4);

/// One simulator's output on the Mac.
#[async_trait]
pub trait IosSimulatorSoundRouting: Send + Sync {
    /// The output now.
    async fn current(&self) -> TrailResult<String>;
    /// Plays into the output with this ID, live.
    async fn select(&self, uid: &str) -> TrailResult<()>;
}

pub struct IosSimulatorSoundRoute {
    udid: String,
    /// CoreSimulator lookups wait on IPC: they stay on this queue, off the async runtime.
    queue: CallbackQueue,
}

impl IosSimulatorSoundRoute {
    /// Follows the Mac's current output.
    pub const SYSTEM_DEFAULT: &'static str = SYSTEM_DEFAULT;

    pub fn new(udid: impl Into<String>) -> Self {
        Self { udid: udid.into(), queue: media_queue("dev.trail.ios-simulator.sound-output") }
    }

    /// Runs `body` on the queue and waits, up to a limit, for the answer it sends.
    async fn request<T: Send + 'static>(
        &self,
        operation: &str,
        body: impl FnOnce(oneshot::Sender<TrailResult<T>>) + Send + 'static,
    ) -> TrailResult<T> {
        let (sender, receiver) = oneshot::channel();
        self.queue.exec_async(move || body(sender));
        with_trail_timeout(
            REQUEST_TIMEOUT,
            &format!("ios_simulator.sound_output.{operation}"),
            Vec::new(),
            async move {
                receiver.await.unwrap_or_else(|_| {
                    Err(TrailError::new(TrailErrorCode::Internal, "The simulator dropped a sound output request."))
                })
            },
        )
        .await
    }
}

/// The answer of a caller that stopped waiting has nowhere to go.
fn answer<T>(sender: oneshot::Sender<TrailResult<T>>, result: TrailResult<T>) {
    let _ = sender.send(result);
}

/// An output the simulator does not offer is replaced by one of its choosing.
fn check(output: &str, wanted: &str) -> TrailResult<()> {
    if output == wanted {
        return Ok(());
    }
    Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "The simulator does not offer that sound output.")
        .detail("reason", "output_not_offered"))
}

#[async_trait]
impl IosSimulatorSoundRouting for IosSimulatorSoundRoute {
    async fn current(&self) -> TrailResult<String> {
        let udid = self.udid.clone();
        self.request("read", move |sender| {
            answer(sender, CoreSimulatorAudioPort::open(&udid).and_then(|port| Ok(port.read()?.output)));
        })
        .await
    }

    async fn select(&self, uid: &str) -> TrailResult<()> {
        let (udid, uid, queue) = (self.udid.clone(), uid.to_owned(), self.queue.clone());
        self.request("select", move |sender| {
            let port = match CoreSimulatorAudioPort::open(&udid) {
                Ok(port) => Arc::new(port),
                Err(error) => return answer(sender, Err(error)),
            };
            // The reply answers when there is one; a request that could not be sent answers here.
            let sender = Arc::new(std::sync::Mutex::new(Some(sender)));
            let take = |sender: &std::sync::Mutex<Option<_>>| {
                sender.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take()
            };
            let (replying, routed, wanted) = (sender.clone(), port.clone(), uid.clone());
            let sent = port.route_output(
                &uid,
                &queue,
                Box::new(move |result| {
                    let result = result.and_then(|()| check(&routed.read()?.output, &wanted));
                    if let Some(sender) = take(&replying) {
                        answer(sender, result);
                    }
                }),
            );
            if let Err(error) = sent
                && let Some(sender) = take(&sender)
            {
                answer(sender, Err(error));
            }
        })
        .await
    }
}
