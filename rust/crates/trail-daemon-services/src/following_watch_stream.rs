//! A watch-only screen stream that outlives the stretch it shows. When the watched stretch ends
//! (the holding Session moved to a new generation, the holder handed the device to another Trail,
//! or this daemon took it), the viewer's connection stays open and the next stretch is opened in
//! its place, so the mirror keeps following the device instead of freezing on the last frame.
//!
//! A stretch that fails without a retry (another protocol, a malformed frame) ends the stream with
//! that failure, and so does a next stretch that cannot open.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use tokio::task::AbortHandle;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_stream::{ScreenStream, ScreenStreamEvent, ScreenStreamTerminal};

static LOG: Logger = Logger::new(Area::Daemon, "screen-stream");

/// Opens the stretch that follows one that ended.
pub type OpenNextStretch = Arc<dyn Fn() -> BoxFuture<'static, TrailResult<ScreenStream>> + Send + Sync>;

pub struct FollowingWatchStream;

impl FollowingWatchStream {
    pub fn make(first: ScreenStream, open_next: OpenNextStretch) -> ScreenStream {
        let stream_id = format!("stream-watch-{}", uuid::Uuid::new_v4());
        let device_id = first.device_id.clone();
        let session_id = first.session_id.clone();
        let generation = first.generation;
        let codec = first.codec;
        let follower = Arc::new(WatchStretchFollower {
            state: Arc::new(Mutex::new(State { current: Some(Arc::new(first)), ..State::default() })),
            open_next,
        });
        let (next, keyframe, rate, close) = (follower.clone(), follower.clone(), follower.clone(), follower);
        ScreenStream::new(
            stream_id,
            device_id,
            session_id,
            generation,
            move || {
                let follower = next.clone();
                async move { follower.next().await }
            },
            move || keyframe.request_keyframe(),
            move || {
                let follower = close.clone();
                async move { follower.close().await }
            },
        )
        .with_codec(codec)
        .with_rate(move |maximum| rate.set_rate(maximum))
    }
}

type Opening = Shared<BoxFuture<'static, Result<(), ScreenStreamTerminal>>>;

#[derive(Default)]
struct State {
    current: Option<Arc<ScreenStream>>,
    /// The next stretch being opened, kept until a reader has seen how it went.
    opening: Option<(Opening, AbortHandle)>,
    closed: bool,
    /// What the viewer asked for, for the stretches still to come.
    rate: Option<u8>,
}

fn lock(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

struct WatchStretchFollower {
    state: Arc<Mutex<State>>,
    open_next: OpenNextStretch,
}

impl WatchStretchFollower {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        loop {
            let (stretch, opening) = {
                let state = lock(&self.state);
                if state.closed {
                    return Ok(None);
                }
                (state.current.clone(), state.opening.as_ref().map(|(opening, _)| opening.clone()))
            };
            if let Some(opening) = opening {
                let outcome = opening.await;
                lock(&self.state).opening = None;
                outcome?;
                continue;
            }
            let Some(stretch) = stretch else { return Ok(None) };
            match stretch.next().await {
                Ok(Some(event)) => return Ok(Some(event)),
                Ok(None) => LOG.debug(
                    "Watched stretch ended; following the device",
                    &[
                        ("device", LogValue::id(&stretch.device_id)),
                        ("generation", LogValue::public(stretch.generation)),
                    ],
                ),
                Err(terminal) => {
                    if !terminal.error.retryable {
                        return Err(terminal);
                    }
                    LOG.debug(
                        "Watched stretch failed; following the device",
                        &[("device", LogValue::id(&stretch.device_id)), ("error", LogValue::error(&terminal.error))],
                    );
                }
            }
            self.replace(&stretch).await;
        }
    }

    fn request_keyframe(&self) {
        let current = lock(&self.state).current.clone();
        if let Some(current) = current {
            current.request_keyframe();
        }
    }

    fn set_rate(&self, maximum: Option<u8>) {
        let current = {
            let mut state = lock(&self.state);
            state.rate = maximum;
            state.current.clone()
        };
        if let Some(current) = current {
            current.set_rate(maximum);
        }
    }

    async fn close(&self) {
        let current = {
            let mut state = lock(&self.state);
            state.closed = true;
            if let Some((_, opening)) = &state.opening {
                opening.abort();
            }
            state.current.take()
        };
        if let Some(current) = current {
            current.close().await;
        }
    }

    /// Closes the ended stretch and starts opening the next one, unless the viewer closed.
    async fn replace(&self, ended: &Arc<ScreenStream>) {
        ended.close().await;
        let mut state = lock(&self.state);
        let still_current = state.current.as_ref().is_some_and(|current| Arc::ptr_eq(current, ended));
        if state.closed || !still_current {
            return;
        }
        state.current = None;
        let shared = self.state.clone();
        let open_next = self.open_next.clone();
        // The task owns the stretch it opens: it is either installed or closed, whoever goes away.
        let task = tokio::spawn(async move {
            match open_next().await {
                Ok(stretch) => {
                    let stretch = Arc::new(stretch);
                    let (late, rate) = {
                        let mut state = lock(&shared);
                        if !state.closed {
                            state.current = Some(stretch.clone());
                        }
                        (state.closed, state.rate)
                    };
                    if late {
                        stretch.close().await;
                    } else {
                        if rate.is_some() {
                            stretch.set_rate(rate);
                        }
                        stretch.request_keyframe();
                    }
                    Ok(())
                }
                Err(error) if lock(&shared).closed || error.code == TrailErrorCode::Cancelled => Ok(()),
                Err(error) => Err(ScreenStreamTerminal::producer_failure(error)),
            }
        });
        let abort = task.abort_handle();
        let opening = task
            .map(|joined| match joined {
                Ok(outcome) => outcome,
                Err(error) if error.is_cancelled() => Ok(()),
                Err(_) => Err(ScreenStreamTerminal::producer_failure(
                    TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        "The next watched screen stream could not open.",
                    )
                    .retryable(true),
                )),
            })
            .boxed()
            .shared();
        state.opening = Some((opening, abort));
    }
}
