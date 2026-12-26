//! The speech follower over a journal the tests write.

use std::time::SystemTime;

use tokio::sync::watch;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{ChangeSignal, DeviceNamespace, TrailError, TrailErrorCode};

use super::*;

/// A speech journal: marks grow by one per phrase; reading since a mark returns what came after.
struct FakeSpeechJournal {
    state: Mutex<JournalState>,
    reads: watch::Sender<usize>,
    signal: ChangeSignal<()>,
}

#[derive(Default)]
struct JournalState {
    phrases: Vec<(u64, String)>,
    last_mark: u64,
    failures: usize,
}

impl JournalState {
    fn write(&mut self, texts: &[&str]) {
        for text in texts {
            self.last_mark += 1;
            self.phrases.push((self.last_mark, (*text).to_owned()));
        }
    }
}

impl FakeSpeechJournal {
    fn new(kept: &[&str]) -> Arc<Self> {
        let mut state = JournalState::default();
        state.write(kept);
        Arc::new(Self { state: Mutex::new(state), reads: watch::Sender::new(0), signal: ChangeSignal::new() })
    }

    fn say(&self, texts: &[&str]) {
        locked(&self.state).write(texts);
        self.signal.notify_all();
    }

    /// The helper or Runner restarted: an empty journal whose marks start again from 1.
    fn restart(&self, texts: &[&str]) {
        let mut state = JournalState::default();
        state.write(texts);
        *locked(&self.state) = state;
        self.signal.notify_all();
    }

    /// A signal with nothing new in the journal.
    fn ping(&self) {
        self.signal.notify_all();
    }

    fn fail_next(&self, count: usize) {
        locked(&self.state).failures = count;
    }

    fn reads(&self) -> usize {
        *self.reads.borrow()
    }

    async fn wait_for_reads(&self, count: usize) {
        self.reads.subscribe().wait_for(|reads| *reads >= count).await.unwrap();
    }

    fn read(&self, mark: Option<ScreenReaderSpeechMark>) -> Result<ScreenReaderSpeechResult, ObservationFailure> {
        self.reads.send_modify(|reads| *reads += 1);
        let mut state = locked(&self.state);
        if state.failures > 0 {
            state.failures -= 1;
            return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The reader is not up.").into());
        }
        let after: Vec<_> =
            state.phrases.iter().filter(|(phrase, _)| mark.is_none_or(|mark| *phrase > mark.value)).collect();
        let next = after.last().map(|(phrase, _)| *phrase).or(mark.map(|mark| mark.value));
        let next = next.unwrap_or(state.last_mark).min(state.last_mark);
        Ok(speech(after.iter().map(|(mark, text)| (*mark, text.as_str())), next))
    }

    fn follower(self: &Arc<Self>) -> DaemonScreenReaderSpeechFollower {
        DaemonScreenReaderSpeechFollower::new(self.following())
    }

    /// Read on the journal's signals alone: the clock stands still, so no timer ever fires.
    fn following(self: &Arc<Self>) -> SpeechFollowing {
        let (signaling, reading) = (self.clone(), self.clone());
        SpeechFollowing {
            debounce: Duration::ZERO,
            clock: Arc::new(FakeRuntimeClock::new(0)),
            ..SpeechFollowing::new(
                Arc::new(move |_| {
                    let changes = signaling.signal.changes(None);
                    Box::pin(async move { Ok(changes) })
                }),
                Arc::new(move |_, mark| {
                    let answer = reading.read(mark);
                    Box::pin(async move { answer })
                }),
            )
        }
    }
}

fn speech<'a>(phrases: impl Iterator<Item = (u64, &'a str)>, next: u64) -> ScreenReaderSpeechResult {
    ScreenReaderSpeechResult {
        device_id: device(),
        session_id: "session".to_owned(),
        generation: 1,
        utterances: phrases
            .map(|(mark, text)| {
                ScreenReaderUtterance::new(text, SystemTime::UNIX_EPOCH, ScreenReaderSpeechMark::new(mark))
            })
            .collect(),
        next: ScreenReaderSpeechMark::new(next),
    }
}

fn device() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, "journal").unwrap()
}

async fn texts(spoken: &mut EventStream<Vec<ScreenReaderUtterance>>) -> Vec<String> {
    let batch = tokio::time::timeout(Duration::from_secs(10), spoken.next()).await.expect("a batch arrives");
    batch.expect("the follow is alive").into_iter().map(|utterance| utterance.text).collect()
}

#[tokio::test]
async fn only_what_is_said_after_the_listener_came_is_delivered_in_batches() {
    let journal = FakeSpeechJournal::new(&["before"]);
    let follower = journal.follower();
    let mut spoken = follower.utterances(&device());
    // The first read only finds "now"; wait for it before speaking.
    journal.wait_for_reads(1).await;
    journal.say(&["one", "two"]);
    assert_eq!(texts(&mut spoken).await, ["one", "two"]);
    journal.say(&["three"]);
    assert_eq!(texts(&mut spoken).await, ["three"]);
}

#[tokio::test]
async fn listeners_of_one_device_share_one_reader_stopped_by_the_last_to_leave() {
    let journal = FakeSpeechJournal::new(&[]);
    let follower = journal.follower();
    let mut second = follower.utterances(&device());
    let mut first = follower.utterances(&device());
    assert_eq!(follower.followed_devices(), HashSet::from([device()]));
    journal.wait_for_reads(1).await;
    journal.say(&["shared"]);
    assert_eq!(texts(&mut first).await, ["shared"]);
    assert_eq!(texts(&mut second).await, ["shared"]);
    assert_eq!(journal.reads(), 2, "one reader for both");

    drop(first);
    journal.say(&["after the first left"]);
    assert_eq!(texts(&mut second).await, ["after the first left"]);
    assert_eq!(follower.followed_devices(), HashSet::from([device()]));

    drop(second);
    assert_eq!(follower.followed_devices(), HashSet::new());
    let let_go = async {
        while journal.signal.observer_count() > 0 {
            tokio::task::yield_now().await;
        }
    };
    tokio::time::timeout(Duration::from_secs(10), let_go).await.expect("the reader lets go of the platform's signal");
}

#[tokio::test]
async fn a_journal_that_starts_over_is_followed_from_its_new_marks() {
    let journal = FakeSpeechJournal::new(&["a", "b", "c"]);
    let follower = journal.follower();
    let mut spoken = follower.utterances(&device());
    journal.wait_for_reads(1).await;
    journal.restart(&[]);
    journal.wait_for_reads(2).await;
    journal.say(&["after restart"]);
    assert_eq!(texts(&mut spoken).await, ["after restart"]);
}

#[tokio::test]
async fn a_restarted_journal_read_past_its_end_is_read_again_from_its_beginning() {
    let journal = FakeSpeechJournal::new(&["a", "b", "c"]);
    let follower = journal.follower();
    let mut spoken = follower.utterances(&device());
    journal.wait_for_reads(1).await;
    // One signal for both: the read that finds the restart asks for what is past mark 3.
    journal.restart(&["after restart"]);
    assert_eq!(texts(&mut spoken).await, ["after restart"]);
}

#[tokio::test(start_paused = true)]
async fn phrases_the_restarted_journal_already_holds_are_delivered_by_the_safety_read() {
    let reads = watch::Sender::new(0);
    // First "now" is at mark 10; the next read comes from a journal that started over and already
    // holds two phrases; later reads find nothing new. No signal at all: the safety read finds it.
    let following = SpeechFollowing::new(
        Arc::new(|_| Box::pin(async { Ok(trail_base::merged_signals(Vec::new())) })),
        Arc::new(move |_, _| {
            reads.send_modify(|reads| *reads += 1);
            let answer = match *reads.borrow() {
                1 => speech([].into_iter(), 10),
                2 => speech([(1, "said at restart"), (2, "and another")].into_iter(), 2),
                _ => speech([].into_iter(), 2),
            };
            Box::pin(async move { Ok(answer) })
        }),
    );
    let follower = DaemonScreenReaderSpeechFollower::new(following);
    let mut spoken = follower.utterances(&device());
    let batch = spoken.next().await.expect("the follow is alive");
    assert_eq!(batch.iter().map(|phrase| phrase.text.as_str()).collect::<Vec<_>>(), ["said at restart", "and another"]);
}

#[tokio::test]
async fn a_failing_read_is_read_again_on_the_next_signal_without_losing_the_listener() {
    let journal = FakeSpeechJournal::new(&[]);
    journal.fail_next(3);
    let follower = journal.follower();
    let mut spoken = follower.utterances(&device());
    journal.wait_for_reads(1).await;
    for count in 2..=4 {
        journal.ping();
        journal.wait_for_reads(count).await;
    }
    journal.say(&["back"]);
    assert_eq!(texts(&mut spoken).await, ["back"]);
}

#[tokio::test(start_paused = true)]
async fn speech_is_read_on_the_platforms_signal_not_on_a_timer() {
    let journal = FakeSpeechJournal::new(&[]);
    let following = SpeechFollowing {
        safety_interval: Duration::from_secs(3_600),
        clock: ContinuousRuntimeClock::shared(),
        ..journal.following()
    };
    let follower = DaemonScreenReaderSpeechFollower::new(following);
    let mut spoken = follower.utterances(&device());
    journal.wait_for_reads(1).await;
    tokio::time::sleep(Duration::from_secs(600)).await;
    assert_eq!(journal.reads(), 1);
    journal.say(&["now"]);
    assert_eq!(texts(&mut spoken).await, ["now"]);
    assert_eq!(journal.reads(), 2);
}
