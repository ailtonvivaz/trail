//! The instance encoder has a single viewer. A mirror and a recording subscribe to that
//! viewer independently. Neither waits for the other's decoder, writer or network connection.
use std::sync::{Arc, Mutex, MutexGuard};

use async_trait::async_trait;
use tokio::sync::{Mutex as AsyncMutex, Notify};
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use trail_base::{ChangeSignal, SharedClock, TrailResult};
use trail_logging::{Area, Logger};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamEvent, ScreenStreamLimits, ScreenStreamTerminal,
    SinglePanelStreamMailbox as Mailbox,
};

use super::{InstanceControl, connection::GeometryFeed, disconnected, video};

static LOG: Logger = Logger::new(Area::Runtime, "instance-video");

pub(super) struct Hub {
    redraw: ChangeSignal<()>,
    current: AsyncMutex<Option<Producer>>,
}

struct Producer {
    feed: Arc<Feed>,
    task: JoinHandle<()>,
}

pub(super) enum Consumer {
    Mirror,
    Recorder,
}

impl Hub {
    pub(super) fn new(redraw: ChangeSignal<()>) -> Self {
        Self { redraw, current: AsyncMutex::default() }
    }

    pub(super) async fn subscribe(
        &self,
        consumer: Consumer,
        control: Arc<dyn InstanceControl>,
        closed: CancellationToken,
        clock: SharedClock,
        geometry: Arc<GeometryFeed>,
    ) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        let mut current = self.current.lock().await;
        if let Some(producer) = current.as_mut() {
            if let Some(subscription) = producer.feed.join(&consumer) {
                return Ok(subscription);
            }
            // The last viewer left. Finish releasing the old socket before starting another.
            if (&mut producer.task).await.is_err() {
                LOG.debug("The previous instance video producer stopped unexpectedly", &[]);
            }
            *current = None;
        }
        let source = tokio::select! {
            biased;
            _ = closed.cancelled() => return Err(disconnected()),
            source = video::open(&*control, &clock) => source?,
        };
        let feed = Arc::new(Feed {
            redraw: self.redraw.clone(),
            viewers: Mutex::default(),
            synchronize: Arc::default(),
            paced: Notify::new(),
            closed,
        });
        let subscription = feed.join(&consumer).ok_or_else(disconnected)?;
        let running = feed.clone();
        let task = tokio::spawn(async move {
            let outcome = tokio::select! {
                biased;
                _ = running.closed.cancelled() => Ok(()),
                result = video::produce(source, &*control, &running, &clock, &geometry) => result,
            };
            running.finish(outcome.err().map(ScreenStreamTerminal::producer_failure));
        });
        *current = Some(Producer { feed, task });
        Ok(subscription)
    }

    pub(super) async fn refresh_configuration(&self) {
        if let Some(producer) = self.current.lock().await.as_ref() {
            producer.feed.synchronize.notify_one();
        }
    }

    pub(super) async fn stop(&self) {
        let mut current = self.current.lock().await;
        if let Some(producer) = current.take() {
            producer.feed.closed.cancel();
            if producer.task.await.is_err() {
                LOG.debug("The instance video producer stopped unexpectedly", &[]);
            }
        }
    }
}

#[derive(Default)]
struct Viewers {
    live: Vec<Arc<Mailbox>>,
    joining: Vec<Arc<Mailbox>>,
    /// The mirrors that need less than every picture. A viewer not listed needs them all.
    rates: Vec<(Arc<Mailbox>, u8)>,
}

impl Viewers {
    /// What serves the most demanding viewer: `None` is every picture.
    fn rate(&self) -> Option<u8> {
        if self.live.len() + self.joining.len() > self.rates.len() {
            return None;
        }
        self.rates.iter().map(|(_, rate)| *rate).max()
    }
}

pub(super) struct Feed {
    redraw: ChangeSignal<()>,
    viewers: Mutex<Viewers>,
    pub(super) synchronize: Arc<Notify>,
    pub(super) paced: Notify,
    closed: CancellationToken,
}

impl Feed {
    fn viewers(&self) -> MutexGuard<'_, Viewers> {
        self.viewers.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    fn join(self: &Arc<Self>, consumer: &Consumer) -> Option<Arc<Subscription>> {
        let mut viewers = self.viewers();
        if self.closed.is_cancelled() {
            return None;
        }
        let sync = self.synchronize.clone();
        let chunks = match consumer {
            Consumer::Mirror => ScreenStreamLimits::MAXIMUM_MAILBOX_CHUNKS,
            Consumer::Recorder => 64,
        };
        // Even the largest accepted keyframe must fit with its configuration.
        let mailbox =
            Arc::new(Mailbox::new(chunks, video::MAX_FRAME_BYTES + 1024, Arc::new(move || sync.notify_one())));
        mailbox.await_next_synchronization_point();
        if !viewers.live.is_empty() && viewers.joining.is_empty() {
            self.synchronize.notify_one();
        }
        viewers.joining.push(mailbox.clone());
        self.paced.notify_one();
        Some(Arc::new(Subscription { feed: self.clone(), mailbox }))
    }

    pub(super) fn rate(&self) -> Option<u8> {
        self.viewers().rate()
    }

    fn set_rate(&self, mailbox: &Arc<Mailbox>, rate: Option<u8>) {
        let mut viewers = self.viewers();
        if !viewers.live.iter().chain(&viewers.joining).any(|viewer| Arc::ptr_eq(viewer, mailbox)) {
            return;
        }
        viewers.rates.retain(|(viewer, _)| !Arc::ptr_eq(viewer, mailbox));
        viewers.rates.extend(rate.map(|rate| (mailbox.clone(), rate)));
        self.paced.notify_one();
    }

    pub(super) fn publish(&self, chunks: &[EncodedScreenChunk]) {
        let mut viewers = self.viewers();
        match chunks {
            [configuration, keyframe] => {
                let Viewers { live, joining, .. } = &mut *viewers;
                live.append(joining);
                for mailbox in live.iter() {
                    mailbox.offer_synchronization_point(configuration.clone(), keyframe.clone());
                }
            }
            [picture] => {
                for mailbox in &viewers.live {
                    mailbox.offer(ScreenStreamEvent::Chunk(picture.clone()));
                }
            }
            _ => unreachable!("a picture, optionally preceded by its configuration"),
        }
        drop(viewers);
        // Observing a tree does not open another encoder or capture a frame by itself.
        self.redraw.notify_all();
    }

    fn leave(&self, mailbox: &Arc<Mailbox>) {
        let mut viewers = self.viewers();
        viewers.joining.retain(|viewer| !Arc::ptr_eq(viewer, mailbox));
        viewers.live.retain(|viewer| !Arc::ptr_eq(viewer, mailbox));
        viewers.rates.retain(|(viewer, _)| !Arc::ptr_eq(viewer, mailbox));
        self.paced.notify_one();
        if viewers.live.is_empty() && viewers.joining.is_empty() {
            self.closed.cancel();
        }
    }

    fn finish(&self, terminal: Option<ScreenStreamTerminal>) {
        let mut viewers = self.viewers();
        self.closed.cancel();
        let Viewers { live, joining, .. } = std::mem::take(&mut *viewers);
        drop(viewers);
        for mailbox in live.into_iter().chain(joining) {
            mailbox.finish(terminal.clone());
        }
    }
}

struct Subscription {
    feed: Arc<Feed>,
    mailbox: Arc<Mailbox>,
}

impl Drop for Subscription {
    fn drop(&mut self) {
        self.cancel();
    }
}

#[async_trait]
impl PlatformScreenStreamSubscription for Subscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        self.mailbox.next().await
    }

    fn request_keyframe(&self) {
        self.mailbox.request_keyframe();
    }

    fn set_rate(&self, maximum_per_second: Option<u8>) {
        self.feed.set_rate(&self.mailbox, maximum_per_second);
    }

    fn cancel(&self) {
        self.mailbox.cancel();
        self.feed.leave(&self.mailbox);
    }
}
