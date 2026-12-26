//! What VoiceOver says, its cursor and the announcements apps post, journaled from the log of the
//! `vot` process. The physical iPhone (`os_trace_relay`) and the iOS Simulator
//! (`simctl spawn … log stream`) emit the same lines, so both feed this one journal and the product
//! reads them identically. Nothing polls: the source pushes entries into `ingest` and subscribers
//! of `changes` are woken.
//!
//! `mark` increases by 1 per phrase starting at 1; `speech(since)` returns phrases with a mark above
//! `since` (all kept ones for `None`) and the second value is the largest mark issued (what to pass
//! as `since` to read only what is new). Announcements have their own marks and ring. Origin comes
//! from the order of the log: a pending announcement note (FIFO) makes the next speech an
//! announcement; else a cursor line since the previous speech makes it an element; else it is
//! system.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use trail_base::stream::EventStream;
use trail_base::{ContinuousRuntimeClock, OwnedTask, SharedClock, monotonic_deadline};
use trail_logging::{Area, LogValue, Logger};

use super::{
    VoiceOverAnnouncement, VoiceOverCursor, VoiceOverLogEntry, VoiceOverLogLine, VoiceOverOrigin, VoiceOverPhrase,
    VoiceOverSpeechReading,
};
use crate::signal_broadcast::IosSignalBroadcast;

static LOG: Logger = Logger::new(Area::Ios, "voiceover-journal");

struct Held {
    request: u64,
    time: SystemTime,
}

#[derive(Default)]
struct State {
    phrases: VecDeque<VoiceOverPhrase>,
    last_mark: u64,
    /// The highest mark readers see. A speech request whose origin waits on a cursor line
    /// (`unpaired_speech`) is held above it, so no reader gets a phrase whose origin changes
    /// afterwards.
    published_mark: u64,
    announcements: VecDeque<VoiceOverAnnouncement>,
    last_announcement_mark: u64,
    request_counter: u64,
    /// The times of announcement notes not yet matched to a speech request (FIFO: a note comes
    /// ~20 ms before its speech).
    pending_notes: VecDeque<SystemTime>,
    /// The time of the last cursor line no speech request took yet.
    unpaired_cursor: Option<SystemTime>,
    /// The last speech request with no cursor yet, held from readers until a cursor line logged
    /// within `SPEECH_FIRST_WINDOW` makes it an element's or the window passes (`System`).
    unpaired_speech: Option<Held>,
    /// Requests the voice has not begun yet, oldest first. The speech queue replaces: when it
    /// begins, it says the newest, and the older ones were dropped.
    waiting_requests: Vec<u64>,
    /// The request the voice is saying, until it completes or is stopped, and the speech queue's id
    /// for it.
    speaking_request: Option<u64>,
    speaking_utterance: Option<String>,
    /// The one-shot deadline that publishes a held request when no later line comes to settle it.
    settle_task: Option<OwnedTask<()>>,
    cursor: Option<VoiceOverCursor>,
    recognized_any: bool,
    unrecognized_count: usize,
    format_unknown: bool,
    format_unknown_since: u64,
    finished: bool,
}

struct Shared {
    source: String,
    clock: SharedClock,
    signals: IosSignalBroadcast,
    state: Mutex<State>,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// A handle; clones share one journal.
#[derive(Clone)]
pub struct VoiceOverLogJournal {
    shared: Arc<Shared>,
}

/// Whether `later` is more than `window` after `earlier`.
fn past(later: SystemTime, earlier: SystemTime, window: Duration) -> bool {
    later.duration_since(earlier).is_ok_and(|elapsed| elapsed > window)
}

/// Whether the two times are at most `window` apart, in either order.
fn near(one: SystemTime, other: SystemTime, window: Duration) -> bool {
    one.duration_since(other).unwrap_or_else(|reversed| reversed.duration()) <= window
}

impl VoiceOverLogJournal {
    pub const PHRASE_LIMIT: usize = 512;
    pub const ANNOUNCEMENT_LIMIT: usize = 256;
    /// Unrecognized marker lines, before any recognized one, that make the format unknown.
    pub const UNRECOGNIZED_LIMIT: usize = 20;
    /// How long an unknown format refuses to start before the next use tries a new stream.
    pub const FORMAT_RETRY_INTERVAL: Duration = Duration::from_secs(60);
    /// How far apart a speech request and a cursor line may be logged to be the same focus move.
    /// VoiceOver logs them in either order: ≤ 10 ms apart in 271 of 296 key commands measured on an
    /// iPad (iOS 26), speech first or cursor first; a touch sets the cursor ~530 ms before it speaks
    /// (iOS Simulator 27.2, it waits for the finger). So a cursor waits up to `CURSOR_FIRST_WINDOW`
    /// for its speech, and a speech only `SPEECH_FIRST_WINDOW` for its cursor. Speech with no cursor
    /// nearby is the reader's own (rotor, hints, alerts).
    pub const CURSOR_FIRST_WINDOW: Duration = Duration::from_secs(1);
    pub const SPEECH_FIRST_WINDOW: Duration = Duration::from_millis(50);
    /// How long an app's announcement note waits for its speech (it comes ~20 ms later); a note
    /// VoiceOver dropped never labels later speech.
    pub const ANNOUNCEMENT_WINDOW: Duration = Duration::from_secs(2);

    /// `source` names where the lines come from (a device id), only for the debug log.
    pub fn new(source: impl Into<String>) -> Self {
        Self::with_clock(source, ContinuousRuntimeClock::shared())
    }

    pub fn with_clock(source: impl Into<String>, clock: SharedClock) -> Self {
        Self {
            shared: Arc::new(Shared {
                source: source.into(),
                clock,
                signals: IosSignalBroadcast::new(),
                state: Mutex::new(State::default()),
            }),
        }
    }

    /// Lines carry the VoiceOver markers but none matched what the parser knows: the log's format
    /// changed. The journal stops reading; the source should stop its stream.
    /// It holds for `FORMAT_RETRY_INTERVAL`; the first use after that judges the format again on a
    /// new stream (VoiceOver may have been restarted or updated), so a burst of odd lines never
    /// disables the reader for the whole Session.
    pub fn is_format_unknown(&self) -> bool {
        let now = self.shared.clock.now();
        let mut state = self.shared.lock();
        if !state.format_unknown {
            return false;
        }
        if now >= monotonic_deadline(Self::FORMAT_RETRY_INTERVAL, state.format_unknown_since) {
            state.format_unknown = false;
            state.recognized_any = false;
            state.unrecognized_count = 0;
            return false;
        }
        true
    }

    pub fn speech(&self, mark: Option<u64>) -> (Vec<VoiceOverPhrase>, u64) {
        let state = self.shared.lock();
        let selected = state
            .phrases
            .iter()
            .filter(|phrase| phrase.mark <= state.published_mark && mark.is_none_or(|since| phrase.mark > since))
            .cloned()
            .collect();
        (selected, mark.unwrap_or(0).max(state.published_mark))
    }

    /// The announcements apps posted after `mark` (all kept ones for `None`) and the mark to read
    /// from next; the same meaning as `speech`, with its own marks.
    pub fn announcements(&self, mark: Option<u64>) -> (Vec<VoiceOverAnnouncement>, u64) {
        let state = self.shared.lock();
        let selected =
            state.announcements.iter().filter(|item| mark.is_none_or(|since| item.mark > since)).cloned().collect();
        (selected, mark.unwrap_or(0).max(state.last_announcement_mark))
    }

    /// The last element VoiceOver focused since the source opened; `None` when none was seen.
    pub fn cursor(&self) -> Option<VoiceOverCursor> {
        self.shared.lock().cursor.clone()
    }

    /// One signal per entry batch that changed something (phrases, an announcement or a cursor), and
    /// when the source ended (`source_ended`). Finishes on `finish`.
    pub fn changes(&self) -> EventStream<()> {
        self.shared.signals.subscribe()
    }

    /// Journals a batch of log entries, in order; one signal at the end when something changed.
    /// Runs inside a Tokio runtime: a speech with no cursor starts a deadline task.
    pub fn ingest(&self, entries: &[VoiceOverLogEntry]) {
        let changed = {
            let mut state = self.shared.lock();
            if state.finished {
                return;
            }
            let mut changed = false;
            for entry in entries {
                if state.format_unknown {
                    break;
                }
                changed |= self.apply(&mut state, entry);
            }
            let excess = state.phrases.len().saturating_sub(Self::PHRASE_LIMIT);
            state.phrases.drain(..excess);
            let excess = state.announcements.len().saturating_sub(Self::ANNOUNCEMENT_LIMIT);
            state.announcements.drain(..excess);
            changed
        };
        if changed {
            self.shared.signals.signal();
        }
    }

    /// The source's stream ended (VoiceOver went off, the stream failed, or its format was
    /// unknown): what was held is published, the cursor and the pending notes are dropped (a new
    /// `vot` starts over), and subscribers wake so a receipt wait or an observer reads again and reopens.
    pub fn source_ended(&self) {
        {
            let mut state = self.shared.lock();
            if state.finished {
                return;
            }
            publish(&mut state);
            state.pending_notes.clear();
            state.cursor = None;
            state.unpaired_cursor = None;
            state.waiting_requests.clear();
            state.speaking_request = None;
            state.speaking_utterance = None;
        }
        self.shared.signals.signal();
    }

    /// Ends every `changes` stream and refuses later entries.
    pub fn finish(&self) {
        {
            let mut state = self.shared.lock();
            state.finished = true;
            state.settle_task = None;
        }
        self.shared.signals.finish();
    }

    /// Publishes a held request as it stands, without waiting for its cursor's deadline.
    pub fn publish_held(&self) {
        publish(&mut self.shared.lock());
    }

    fn hold_for_cursor(&self, state: &mut State, request: u64, time: SystemTime) {
        state.unpaired_speech = Some(Held { request, time });
        let shared: Weak<Shared> = Arc::downgrade(&self.shared);
        let clock = self.shared.clock.clone();
        let deadline = monotonic_deadline(Self::SPEECH_FIRST_WINDOW, clock.now());
        state.settle_task = Some(OwnedTask::spawn(async move {
            clock.sleep_until(deadline).await;
            if let Some(shared) = shared.upgrade() {
                settle(&shared, request);
            }
        }));
    }

    fn apply(&self, state: &mut State, entry: &VoiceOverLogEntry) -> bool {
        let time = entry.time;
        let line = VoiceOverLogLine::parse(&entry.message);
        // A held request is settled by any later line logged past its window, or by the next speech
        // or note.
        if let Some(held) = &state.unpaired_speech {
            let late = past(time, held.time, Self::SPEECH_FIRST_WINDOW);
            let next = matches!(line, Some(VoiceOverLogLine::Speech(_) | VoiceOverLogLine::Announcement(_)));
            if late || next {
                publish(state);
            }
        }
        match line {
            None => false,
            Some(VoiceOverLogLine::Speech(parts)) => {
                state.recognized_any = true;
                state.request_counter += 1;
                let request = state.request_counter;
                state.pending_notes.retain(|note| !past(time, *note, Self::ANNOUNCEMENT_WINDOW));
                let mut held = false;
                let origin = if state.pending_notes.pop_front().is_some() {
                    // An announcement is never the speech a pending cursor waits for.
                    state.unpaired_cursor = None;
                    VoiceOverOrigin::Announcement
                } else if state.unpaired_cursor.is_some_and(|cursor| near(time, cursor, Self::CURSOR_FIRST_WINDOW)) {
                    state.unpaired_cursor = None;
                    VoiceOverOrigin::Element
                } else {
                    held = true;
                    VoiceOverOrigin::System
                };
                if !parts.is_empty() {
                    state.waiting_requests.push(request);
                }
                for part in parts {
                    state.last_mark += 1;
                    let mut phrase = VoiceOverPhrase::new(part, time, state.last_mark, request);
                    phrase.origin = origin;
                    state.phrases.push_back(phrase);
                }
                if held {
                    self.hold_for_cursor(state, request, time);
                } else {
                    state.published_mark = state.last_mark;
                }
                true
            }
            Some(VoiceOverLogLine::Announcement(announcement)) => {
                state.recognized_any = true;
                state.last_announcement_mark += 1;
                state.pending_notes.push_back(time);
                state.announcements.push_back(VoiceOverAnnouncement {
                    text: announcement.text,
                    time,
                    mark: state.last_announcement_mark,
                    pid: announcement.pid,
                    process_name: announcement.process_name,
                });
                true
            }
            Some(VoiceOverLogLine::Cursor(cursor)) => {
                state.recognized_any = true;
                let speech = state
                    .unpaired_speech
                    .as_ref()
                    .filter(|held| near(time, held.time, Self::SPEECH_FIRST_WINDOW))
                    .map(|held| held.request);
                if let Some(request) = speech {
                    // The speech came first: it was this element's.
                    state.unpaired_cursor = None;
                    update_phrases(state, request, |phrase| phrase.origin = VoiceOverOrigin::Element);
                    publish(state);
                } else {
                    state.unpaired_cursor = Some(time);
                }
                state.cursor = Some(VoiceOverCursor {
                    label: cursor.label,
                    frame: cursor.frame,
                    bundle_id: cursor.bundle_id,
                    time,
                });
                true
            }
            // The speech queue's lines time the requests; they never vouch for the log's format,
            // which only the request, cursor and note lines do.
            Some(VoiceOverLogLine::SpeechStarted { utterance }) => voice_started(state, utterance, time),
            // One already stopped, or that another replaced, is not the one being said any more.
            Some(VoiceOverLogLine::SpeechCompleted { utterance }) => {
                state.speaking_utterance.as_ref() == Some(&utterance) && voice_stopped(state, time, false)
            }
            Some(VoiceOverLogLine::SpeechStopped { cut }) => voice_stopped(state, time, cut),
            Some(VoiceOverLogLine::Unrecognized { marker }) => {
                LOG.debug(
                    "VoiceOver log line not recognized",
                    &[("source", LogValue::id(&self.shared.source)), ("marker", LogValue::private(marker))],
                );
                if state.recognized_any {
                    return false;
                }
                state.unrecognized_count += 1;
                if state.unrecognized_count >= Self::UNRECOGNIZED_LIMIT {
                    state.format_unknown = true;
                    state.format_unknown_since = self.shared.clock.now();
                    LOG.debug(
                        "VoiceOver log format unknown: only unrecognized lines; the journal stays empty",
                        &[
                            ("source", LogValue::id(&self.shared.source)),
                            ("count", LogValue::public(state.unrecognized_count)),
                        ],
                    );
                }
                false
            }
        }
    }
}

/// Publishes what is held and cancels its deadline.
fn publish(state: &mut State) {
    state.unpaired_speech = None;
    state.settle_task = None;
    state.published_mark = state.last_mark;
}

/// Called by the deadline: the held request is the reader's own unless a cursor took it meanwhile.
fn settle(shared: &Shared, request: u64) {
    {
        let mut state = shared.lock();
        if state.finished || state.unpaired_speech.as_ref().map(|held| held.request) != Some(request) {
            return;
        }
        publish(&mut state);
    }
    shared.signals.signal();
}

/// Applies `change` to every phrase of `request` still in the ring.
fn update_phrases(state: &mut State, request: u64, change: impl Fn(&mut VoiceOverPhrase)) {
    for phrase in state.phrases.iter_mut().rev() {
        if phrase.request == request {
            change(phrase);
        } else if phrase.request < request {
            break;
        }
    }
}

/// The voice began the newest waiting request; the older waiting ones were dropped unsaid.
fn voice_started(state: &mut State, utterance: Option<String>, time: SystemTime) -> bool {
    let Some(request) = state.waiting_requests.pop() else { return false };
    // A voice still speaking with no stop logged: the new one cut it.
    if let Some(speaking) = state.speaking_request {
        update_phrases(state, speaking, |phrase| {
            phrase.ended_at = Some(time);
            phrase.interrupted = Some(true);
        });
    }
    for dropped in std::mem::take(&mut state.waiting_requests) {
        update_phrases(state, dropped, |phrase| phrase.interrupted = Some(true));
    }
    state.speaking_request = Some(request);
    state.speaking_utterance = utterance;
    update_phrases(state, request, |phrase| phrase.started_at = Some(time));
    true
}

fn voice_stopped(state: &mut State, time: SystemTime, cut: bool) -> bool {
    let Some(request) = state.speaking_request.take() else { return false };
    state.speaking_utterance = None;
    update_phrases(state, request, |phrase| {
        phrase.ended_at = Some(time);
        phrase.interrupted = Some(cut);
    });
    true
}

#[async_trait]
impl VoiceOverSpeechReading for VoiceOverLogJournal {
    async fn speech(&self, mark: Option<u64>) -> (Vec<VoiceOverPhrase>, u64) {
        Self::speech(self, mark)
    }
}
