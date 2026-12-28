//! One connection's long-lived screen stream and its single close.

use std::fmt;
use std::sync::{Arc, Mutex, PoisonError};

use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{InteractivePointerEvent, ScreenTouchEvent};
use trail_session::SessionHandle;
use trail_stream::{ScreenStream, ScreenStreamCodec, ScreenStreamEvent, ScreenStreamTerminal};

use crate::daemon_application_models::{CloseObserver, OpenedSession, ScreenStreamRelease, SessionHoldReleaseReason};
use crate::screen_stream_interactive_command::ScreenStreamInteractiveCommand;
use crate::screen_stream_pointer_controller::ScreenStreamPointerController;

/// Which Session a stream shows: the identity `stream.opened` and every event carry.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScreenStreamIdentity {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
}

/// How the stream reaches its Session.
#[derive(Clone)]
enum Access {
    Owned(Arc<SessionHandle>, Arc<ScreenStreamPointerController>),
    /// No lease: nothing on the Session can be asked through it.
    Watching,
}

type Closing = Shared<BoxFuture<'static, ScreenStreamRelease>>;

/// Owns one screen stream for a connection: either with its own Runtime Session handle (the
/// mirror, which can also drive the device) or watching a Session it holds no lease on
/// ([`watching`](Self::watching)), which only shows the screen.
pub struct ScreenStreamController {
    pub connection_id: String,
    pub identity: ScreenStreamIdentity,
    access: Access,
    stream: Arc<ScreenStream>,
    on_close: CloseObserver,
    closing: Mutex<Option<Closing>>,
}

impl fmt::Debug for ScreenStreamController {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ScreenStreamController")
            .field("connection_id", &self.connection_id)
            .field("stream_id", &self.stream.stream_id)
            .field("identity", &self.identity)
            .field("watching", &self.is_watching())
            .finish_non_exhaustive()
    }
}

impl ScreenStreamController {
    pub fn new(
        connection_id: impl Into<String>,
        opened: OpenedSession,
        stream: ScreenStream,
        on_close: CloseObserver,
    ) -> Self {
        let identity = ScreenStreamIdentity {
            device_id: opened.snapshot.device_id,
            session_id: opened.snapshot.session_id,
            generation: opened.snapshot.generation,
        };
        let handle = Arc::new(opened.handle);
        let access = Access::Owned(handle.clone(), ScreenStreamPointerController::new(handle));
        Self::with_access(connection_id.into(), identity, access, stream, on_close)
    }

    /// A watch-only stream (`RuntimeCoordinator::watch_screen_stream`).
    pub fn watching(connection_id: impl Into<String>, stream: ScreenStream, on_close: CloseObserver) -> Self {
        let identity = ScreenStreamIdentity {
            device_id: stream.device_id.clone(),
            session_id: stream.session_id.clone(),
            generation: stream.generation,
        };
        Self::with_access(connection_id.into(), identity, Access::Watching, stream, on_close)
    }

    fn with_access(
        connection_id: String,
        identity: ScreenStreamIdentity,
        access: Access,
        stream: ScreenStream,
        on_close: CloseObserver,
    ) -> Self {
        Self { connection_id, identity, access, stream: Arc::new(stream), on_close, closing: Mutex::new(None) }
    }

    pub fn stream_id(&self) -> &str {
        &self.stream.stream_id
    }

    /// The codec every chunk carries, announced in `stream.opened`.
    pub fn codec(&self) -> ScreenStreamCodec {
        self.stream.codec
    }

    /// A watch-only stream: no touches, no input, no lease.
    pub fn is_watching(&self) -> bool {
        matches!(self.access, Access::Watching)
    }

    pub async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        self.stream.next().await
    }

    pub fn request_keyframe(&self) {
        self.stream.request_keyframe();
    }

    pub fn set_rate(&self, maximum_per_second: Option<u8>) {
        self.stream.set_rate(maximum_per_second);
    }

    /// The device's touches from anyone but this stream's own lease (`ScreenStream::take_touches`);
    /// none on a watch-only stream.
    pub fn take_touches(&self) -> Option<EventStream<ScreenTouchEvent>> {
        self.stream.take_touches()
    }

    /// The stream is host-only: its readiness and liveness pings never start a Runner. A watch-only
    /// stream holds no lease to confirm: the Session it shows ends it when it retires.
    pub async fn ping(&self) -> TrailResult<()> {
        match &self.access {
            Access::Owned(handle, _) => handle.access().confirm_lease_readiness().await.map(drop),
            Access::Watching => Ok(()),
        }
    }

    pub async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        self.pointer()?.perform(event).await
    }

    pub async fn perform_interactive_command(&self, command: ScreenStreamInteractiveCommand) -> TrailResult<()> {
        self.pointer()?.perform_atomic(command).await
    }

    fn pointer(&self) -> TrailResult<&Arc<ScreenStreamPointerController>> {
        match &self.access {
            Access::Owned(_, pointer) => Ok(pointer),
            Access::Watching => Err(TrailError::new(
                TrailErrorCode::InputUnsupported,
                "This screen stream only watches the device: it takes no input.",
            )
            .detail("reason", "watch_only")),
        }
    }

    /// The first reason wins. The close runs to its end even when the caller goes away.
    pub async fn close(&self, reason: SessionHoldReleaseReason) -> ScreenStreamRelease {
        let closing = {
            let mut closing = self.closing.lock().unwrap_or_else(PoisonError::into_inner);
            closing.get_or_insert_with(|| self.start_closing(reason)).clone()
        };
        closing.await
    }

    fn start_closing(&self, reason: SessionHoldReleaseReason) -> Closing {
        let release = ScreenStreamRelease {
            connection_id: self.connection_id.clone(),
            stream_id: self.stream.stream_id.clone(),
            device_id: self.identity.device_id.clone(),
            session_id: self.identity.session_id.clone(),
            generation: self.identity.generation,
            reason,
        };
        let access = self.access.clone();
        let stream = self.stream.clone();
        let on_close = self.on_close.clone();
        let connection_id = self.connection_id.clone();
        let task = tokio::spawn(async move {
            match access {
                Access::Owned(handle, pointer) => {
                    pointer.close().await;
                    stream.close().await;
                    handle.close();
                }
                Access::Watching => stream.close().await,
            }
            on_close(connection_id).await;
        });
        // The task fails only when the runtime is shutting down; the lease ends with it.
        task.map(move |_| release).boxed().shared()
    }
}
