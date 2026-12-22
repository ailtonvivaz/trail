//! One reader of each device's screen reader speech, shared by everything that listens to it.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use futures_util::future::BoxFuture;
use serde::Serialize;
use trail_base::{
    Buffering, ContinuousRuntimeClock, DeviceId, EventSender, EventStream, OwnedTask, SharedClock, event_stream,
};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{ScreenReaderSpeechMark, ScreenReaderSpeechResult, ScreenReaderUtterance};

use super::{SignaledObservationRetry, SignaledObservationSource};
use crate::locking::locked;
use crate::wire::ObservationFailure;

static LOG: Logger = Logger::new(Area::Daemon, "screen-reader-speech");

pub type ReadSpeech = Arc<
    dyn Fn(
            DeviceId,
            Option<ScreenReaderSpeechMark>,
        ) -> BoxFuture<'static, Result<ScreenReaderSpeechResult, ObservationFailure>>
        + Send
        + Sync,
>;
pub type OpenSpeechSignals =
    Arc<dyn Fn(DeviceId) -> BoxFuture<'static, Result<EventStream<()>, ObservationFailure>> + Send + Sync>;

/// How a follower reads a device's speech journal.
///
/// The journal is read from its last mark when the platform says it grew (`signals`), never on a
/// timer. A source that cannot open or ends is opened again with a backoff, sooner on `recoveries`
/// (the reader turned on); `safety_interval` is the net while it is down. The loop is the topics'
/// own [`SignaledObservationSource`], so a burst of signals is one read.
#[derive(Clone)]
pub struct SpeechFollowing {
    pub safety_interval: Duration,
    pub debounce: Duration,
    pub signal_retry: SignaledObservationRetry,
    pub clock: SharedClock,
    pub signals: OpenSpeechSignals,
    pub recoveries: Arc<dyn Fn() -> EventStream<()> + Send + Sync>,
    pub read: ReadSpeech,
}

impl SpeechFollowing {
    pub fn new(signals: OpenSpeechSignals, read: ReadSpeech) -> Self {
        Self {
            safety_interval: Duration::from_secs(30),
            debounce: Duration::from_millis(50),
            signal_retry: SignaledObservationRetry::default(),
            clock: ContinuousRuntimeClock::shared(),
            signals,
            recoveries: Arc::new(|| {
                let (sender, stream) = event_stream(Buffering::Newest(1));
                sender.finish();
                stream
            }),
            read,
        }
    }
}

/// Follows each device's screen reader speech for whoever needs it: one reader of the device's
/// speech journal, shared by every listener and alive only while somebody listens.
#[derive(Clone)]
pub struct DaemonScreenReaderSpeechFollower {
    shared: Arc<Shared>,
}

struct Shared {
    following: SpeechFollowing,
    follows: Mutex<Follows>,
}

#[derive(Default)]
struct Follows {
    by_device: HashMap<DeviceId, Follow>,
    next_listener: u64,
}

struct Follow {
    _reading: OwnedTask<()>,
    listeners: BTreeMap<u64, EventSender<Vec<ScreenReaderUtterance>>>,
}

impl DaemonScreenReaderSpeechFollower {
    pub fn new(following: SpeechFollowing) -> Self {
        Self { shared: Arc::new(Shared { following, follows: Mutex::default() }) }
    }

    /// What the reader says on `device_id` from now on, one batch per journal read that found
    /// speech, in mark order. Phrases said before the call are not delivered: they belong to before
    /// the listener came. The stream ends only when its consumer drops it.
    pub fn utterances(&self, device_id: &DeviceId) -> EventStream<Vec<ScreenReaderUtterance>> {
        let (sender, utterances) = event_stream(Buffering::Unbounded);
        let mut follows = locked(&self.shared.follows);
        follows.next_listener += 1;
        let listener = follows.next_listener;
        let (shared, device) = (Arc::downgrade(&self.shared), device_id.clone());
        sender.on_termination(move |_| {
            if let Some(shared) = shared.upgrade() {
                shared.remove(listener, &device);
            }
        });
        follows
            .by_device
            .entry(device_id.clone())
            .or_insert_with(|| {
                LOG.debug("Screen reader speech follow started", &[("deviceId", LogValue::id(device_id))]);
                Follow { _reading: self.shared.follow(device_id), listeners: BTreeMap::new() }
            })
            .listeners
            .insert(listener, sender);
        utterances
    }

    /// The devices whose journal is being read.
    pub fn followed_devices(&self) -> HashSet<DeviceId> {
        locked(&self.shared.follows).by_device.keys().cloned().collect()
    }
}

impl Shared {
    fn remove(&self, listener: u64, device_id: &DeviceId) {
        let mut follows = locked(&self.follows);
        let Some(follow) = follows.by_device.get_mut(device_id) else { return };
        let left = follow.listeners.remove(&listener);
        let stopped = if left.is_some() && follow.listeners.is_empty() {
            LOG.debug("Screen reader speech follow stopped", &[("deviceId", LogValue::id(device_id))]);
            follows.by_device.remove(device_id)
        } else {
            None
        };
        drop(follows);
        drop((left, stopped));
    }

    fn deliver(&self, utterances: &[ScreenReaderUtterance], device_id: &DeviceId) {
        let follows = locked(&self.follows);
        let Some(follow) = follows.by_device.get(device_id) else { return };
        for listener in follow.listeners.values() {
            listener.send(utterances.to_vec());
        }
    }

    fn follow(self: &Arc<Self>, device_id: &DeviceId) -> OwnedTask<()> {
        let following = &self.following;
        let journal = Arc::new(SpeechJournal {
            device_id: device_id.clone(),
            read: following.read.clone(),
            follower: Arc::downgrade(self),
            state: Mutex::default(),
        });
        let (signals, signal_device) = (following.signals.clone(), device_id.clone());
        let source = SignaledObservationSource {
            safety_interval: Some(following.safety_interval),
            signal_retry: following.signal_retry,
            clock: following.clock.clone(),
            recoveries: following.recoveries.clone(),
            needs_recovery: |reading| *reading == SpeechReading::Failed,
            ..SignaledObservationSource::new(
                "screenReaderSpeech",
                following.debounce,
                Arc::new(move || signals(signal_device.clone())),
                Arc::new(move || {
                    let journal = journal.clone();
                    Box::pin(async move { journal.next().await })
                }),
            )
        };
        let device_id = device_id.clone();
        OwnedTask::spawn(async move {
            // The journal delivers what it finds itself (the source keeps only the newest reading,
            // which must never drop a batch); the values only mark progress.
            let mut readings = source.values();
            loop {
                match readings.next().await {
                    Ok(Some(_)) => {}
                    Ok(None) => break,
                    Err(error) => {
                        LOG.debug(
                            "Screen reader speech follow ended",
                            &[
                                ("deviceId", LogValue::id(&device_id)),
                                ("error.type", LogValue::public(error.type_name())),
                            ],
                        );
                        break;
                    }
                }
            }
        })
    }
}

/// What one read found: the mark moved, or the read failed.
#[derive(Clone, Copy, PartialEq, Serialize)]
enum SpeechReading {
    At(ScreenReaderSpeechMark),
    Failed,
}

#[derive(Default)]
struct SpeechJournalState {
    /// `None` until the first read: that read only finds where "now" is in the journal.
    mark: Option<ScreenReaderSpeechMark>,
    failing: bool,
}

/// The journal of one device read from its last mark, delivering every new phrase.
struct SpeechJournal {
    device_id: DeviceId,
    read: ReadSpeech,
    follower: Weak<Shared>,
    state: Mutex<SpeechJournalState>,
}

impl SpeechJournal {
    /// The speech after `mark`. A journal that started over has nothing past the old mark: what it
    /// holds already is read from its beginning.
    async fn speech(
        &self,
        mark: Option<ScreenReaderSpeechMark>,
    ) -> Result<ScreenReaderSpeechResult, ObservationFailure> {
        let speech = (self.read)(self.device_id.clone(), mark).await?;
        let started_over = mark.is_some_and(|mark| speech.next < mark);
        if started_over && speech.next.value > 0 && speech.utterances.is_empty() {
            return (self.read)(self.device_id.clone(), None).await;
        }
        Ok(speech)
    }

    /// Reads once (the source never overlaps its reads); a failure is a reading, not an error, so
    /// the follow goes on and the source's recovery and safety read bring it back.
    async fn next(&self) -> Result<SpeechReading, ObservationFailure> {
        let mark = locked(&self.state).mark;
        let device = ("deviceId", LogValue::id(&self.device_id));
        let speech = match self.speech(mark).await {
            Ok(speech) => speech,
            Err(ObservationFailure::Cancelled) => return Err(ObservationFailure::Cancelled),
            Err(error) => {
                let first = !std::mem::replace(&mut locked(&self.state).failing, true);
                if first {
                    LOG.debug(
                        "Screen reader speech read failed; reading again on the next signal or recovery",
                        &[device, ("error.type", LogValue::public(error.type_name()))],
                    );
                }
                return Ok(SpeechReading::Failed);
            }
        };
        if mark.is_some_and(|mark| speech.next < mark) {
            // The journal started over (helper or Runner restarted): its marks are new. What this
            // read returned is from the new journal, said after the listener came.
            LOG.debug("Screen reader speech journal restarted", std::slice::from_ref(&device));
        }
        if mark.is_some()
            && !speech.utterances.is_empty()
            && let Some(follower) = self.follower.upgrade()
        {
            follower.deliver(&speech.utterances, &self.device_id);
        }
        let recovered = {
            let mut state = locked(&self.state);
            state.mark = Some(speech.next);
            std::mem::replace(&mut state.failing, false)
        };
        if recovered {
            LOG.debug("Screen reader speech read back", &[device]);
        }
        Ok(SpeechReading::At(speech.next))
    }
}

#[cfg(test)]
#[path = "daemon_screen_reader_speech_follower_tests.rs"]
mod tests;
