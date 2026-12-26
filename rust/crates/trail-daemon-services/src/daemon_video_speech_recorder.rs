//! Keeps what the device's screen reader says during a video on the video's timeline: one
//! `speech` event per phrase, at the time the voice began it, with when it stopped and whether it
//! was cut short, as the device tells.
//!
//! A phrase reaches the follower as soon as the reader asks to say it; its timing comes later. So
//! each phrase waits here until the device settles it (the voice stopped it, or dropped it before
//! it began) and only then is written, once. A device that tells no timing at all has its phrases
//! written when the next piece of feedback comes, at the time the reader asked; a phrase the device
//! dropped before saying it is never written.
//!
//! What the device says is read again from the oldest waiting phrase on every batch, so the timing
//! arrives even when the follower only reports new phrases.
//!
//! The video may outlive the device's connection: the journal then starts over in the next Session,
//! with marks from the beginning, and the recording goes on from there.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::SystemTime;

use futures_util::future::BoxFuture;
use trail_base::{EventStream, OwnedTask, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenVideoEvent, ScreenVideoEventKind, ScreenVideoSpeech, ScreenVideoSpeechOrigin};
use trail_tools::{
    ScreenReaderSpeechMark, ScreenReaderSpeechResult, ScreenReaderUtterance, ScreenReaderUtteranceOrigin,
};

static LOG: Logger = Logger::new(Area::Daemon, "captures");

/// Reads the reader's journal after a mark.
pub type ReadScreenReaderSpeech = Arc<
    dyn Fn(Option<ScreenReaderSpeechMark>) -> BoxFuture<'static, TrailResult<ScreenReaderSpeechResult>> + Send + Sync,
>;
/// Appends to the video's timeline.
pub type WriteScreenVideoEvent = Arc<dyn Fn(ScreenVideoEvent) + Send + Sync>;

#[derive(Default)]
struct State {
    waiting: Vec<ScreenReaderUtterance>,
    /// The highest mark taken; the phrases after it are the ones the follower has not delivered yet.
    highest: Option<ScreenReaderSpeechMark>,
    /// True once any phrase came with timing: the device tells, so phrases wait for it.
    device_tells_timing: bool,
    relay: Option<OwnedTask<()>>,
    finished: bool,
    /// How many phrases went on the timeline.
    recorded: usize,
}

struct Inner {
    /// The wall-clock time of the video's first instant.
    zero: SystemTime,
    read: ReadScreenReaderSpeech,
    write: WriteScreenVideoEvent,
    state: Mutex<State>,
}

#[derive(Clone)]
pub struct DaemonVideoSpeechRecorder {
    inner: Arc<Inner>,
}

impl DaemonVideoSpeechRecorder {
    /// How many phrases may wait for their timing; past it the oldest is written as it stands.
    pub const WAITING_LIMIT: usize = 128;

    pub fn new(zero: SystemTime, read: ReadScreenReaderSpeech, write: WriteScreenVideoEvent) -> Self {
        Self { inner: Arc::new(Inner { zero, read, write, state: Mutex::default() }) }
    }

    /// Follows `batches` (the speech follower's: only what is said from now on) until `finish`.
    /// False when it already finished (the video stopped first) or already follows.
    pub fn start(&self, mut batches: EventStream<Vec<ScreenReaderUtterance>>) -> bool {
        let mut state = self.inner.state();
        if state.finished || state.relay.is_some() {
            return false;
        }
        let weak = Arc::downgrade(&self.inner);
        state.relay = Some(OwnedTask::spawn(async move {
            while let Some(batch) = batches.next().await {
                let Some(inner) = weak.upgrade() else { return };
                inner.take(batch).await;
            }
        }));
        true
    }

    /// Takes new phrases and writes those the device has settled.
    pub async fn take(&self, batch: Vec<ScreenReaderUtterance>) {
        self.inner.take(batch).await;
    }

    /// Stops following, reads the timing once more and writes every phrase still waiting. Returns
    /// how many phrases went on the timeline. `device_away`: the device's connection is gone and is
    /// not read, so closing the video never waits for it.
    pub async fn finish(&self, device_away: bool) -> usize {
        let highest = {
            let mut state = self.inner.state();
            state.finished = true;
            state.relay = None;
            state.highest
        };
        if !device_away {
            // What the reader said just before the stop, not delivered yet.
            if let Some(highest) = highest {
                match (self.inner.read)(Some(highest)).await {
                    Ok(result) => self
                        .inner
                        .state()
                        .waiting
                        .extend(result.utterances.into_iter().filter(|utterance| utterance.mark > highest)),
                    Err(error) => LOG.debug(
                        "Screen reader speech at the video's end not read",
                        &[("error.type", LogValue::error(&error))],
                    ),
                }
            }
            self.inner.refresh().await;
        }
        self.inner.write_settled(true);
        self.inner.state().recorded
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    async fn take(&self, batch: Vec<ScreenReaderUtterance>) {
        for utterance in batch {
            // The follower delivers each phrase once, in mark order: a mark already passed is a new
            // journal's. The one before it has no more timing to tell.
            let restarted = self.state().highest.is_some_and(|highest| utterance.mark <= highest);
            if restarted {
                let lost = std::mem::take(&mut self.state().waiting);
                for lost in lost {
                    self.record(&lost);
                }
            }
            let mut state = self.state();
            state.highest = Some(utterance.mark);
            state.waiting.push(utterance);
        }
        self.refresh().await;
        self.write_settled(false);
    }

    /// Reads the waiting phrases again, for the timing that came after them.
    async fn refresh(&self) {
        let oldest = self.state().waiting.iter().map(|utterance| utterance.mark).min();
        let Some(oldest) = oldest else { return };
        let since = (oldest.value > 0).then(|| ScreenReaderSpeechMark::new(oldest.value - 1));
        let fresh = match (self.read)(since).await {
            Ok(fresh) => fresh,
            Err(error) if error.code == TrailErrorCode::Cancelled => return,
            Err(error) => {
                LOG.debug(
                    "Screen reader speech not read again for the video; writing it as it stands",
                    &[("error.type", LogValue::error(&error))],
                );
                return;
            }
        };
        let by_mark: HashMap<ScreenReaderSpeechMark, ScreenReaderUtterance> =
            fresh.utterances.into_iter().map(|utterance| (utterance.mark, utterance)).collect();
        let mut state = self.state();
        for utterance in &mut state.waiting {
            // A journal that started over reuses marks for other phrases: keep what was seen.
            if let Some(update) = by_mark.get(&utterance.mark).filter(|update| update.text == utterance.text) {
                *utterance = update.clone();
            }
        }
        state.waiting.sort_by_key(|utterance| utterance.mark);
    }

    fn write_settled(&self, last: bool) {
        let settled = {
            let mut state = self.state();
            if state.waiting.iter().any(|utterance| utterance.started_at.is_some() || utterance.is_settled()) {
                state.device_tells_timing = true;
            }
            let waiting = std::mem::take(&mut state.waiting);
            let mut settled = Vec::new();
            let mut kept = Vec::new();
            for (index, utterance) in waiting.iter().enumerate() {
                let done = last
                    || utterance.is_settled()
                    // No timing from this device: the next piece of feedback ends this one.
                    || (!state.device_tells_timing
                        && waiting[index + 1..]
                            .iter()
                            .any(|later| later.group.is_none() || later.group != utterance.group));
                if done {
                    settled.push(utterance.clone());
                } else {
                    kept.push(utterance.clone());
                }
            }
            let over = kept.len().saturating_sub(DaemonVideoSpeechRecorder::WAITING_LIMIT);
            settled.extend(kept.drain(..over));
            state.waiting = kept;
            settled
        };
        for utterance in settled {
            self.record(&utterance);
        }
    }

    fn record(&self, utterance: &ScreenReaderUtterance) {
        {
            let mut state = self.state();
            // Dropped before the voice began it: never said.
            if state.device_tells_timing && utterance.started_at.is_none() && utterance.interrupted == Some(true) {
                return;
            }
            state.recorded += 1;
        }
        let start = self.offset(utterance.started_at.unwrap_or(utterance.timestamp));
        let mut event = ScreenVideoEvent::new(start, ScreenVideoEventKind::Speech);
        event.speech = Some(ScreenVideoSpeech {
            text: utterance.text.clone(),
            end_t: utterance.ended_at.map(|ended| start.max(self.offset(ended))),
            interrupted: utterance.interrupted,
            group: utterance.group.clone(),
            origin: utterance.origin.map(|origin| match origin {
                ScreenReaderUtteranceOrigin::Element => ScreenVideoSpeechOrigin::Element,
                ScreenReaderUtteranceOrigin::Announcement => ScreenVideoSpeechOrigin::Announcement,
                ScreenReaderUtteranceOrigin::System => ScreenVideoSpeechOrigin::System,
            }),
        });
        (self.write)(event);
    }

    /// Nanoseconds from the video's start, kept to the microsecond: the devices time speech no
    /// finer.
    fn offset(&self, date: SystemTime) -> u64 {
        date.duration_since(self.zero).map_or(0, |span| (span.as_secs_f64() * 1_000_000.0).round() as u64 * 1000)
    }
}
