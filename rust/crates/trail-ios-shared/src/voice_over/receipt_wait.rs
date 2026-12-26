//! How a command receipt waits for what VoiceOver says, the same on the physical iPhone and the iOS
//! Simulator.

use std::time::Duration;

use trail_base::stream::EventStream;
use trail_base::{RuntimeClock, monotonic_deadline};

use super::{VoiceOverPhrase, VoiceOverSpeechReading};

pub struct VoiceOverReceiptWait;

impl VoiceOverReceiptWait {
    /// The phrases after `since`, once VoiceOver has been quiet for `quiet` (at most `wait`). Woken
    /// by the journal's `signals` (subscribe BEFORE sending the input, so a signal it causes is
    /// never missed) and by one timer for the next deadline; nothing wakes on a fixed interval.
    pub async fn await_speech(
        since: u64,
        wait: Duration,
        quiet: Duration,
        reader: &dyn VoiceOverSpeechReading,
        mut signals: EventStream<()>,
        clock: &dyn RuntimeClock,
    ) -> Vec<VoiceOverPhrase> {
        let deadline = monotonic_deadline(wait, clock.now());
        let mut phrases = reader.speech(Some(since)).await.0;
        let mut last_change = clock.now();
        loop {
            let now = clock.now();
            if now >= deadline {
                break;
            }
            let mut wake_at = deadline;
            if !phrases.is_empty() {
                let quiet_at = monotonic_deadline(quiet, last_change);
                if now >= quiet_at {
                    break;
                }
                wake_at = deadline.min(quiet_at);
            }
            tokio::select! {
                biased;
                signal = signals.next() => {
                    if signal.is_none() {
                        break;
                    }
                    let latest = reader.speech(Some(since)).await.0;
                    if latest.len() != phrases.len() {
                        last_change = clock.now();
                    }
                    phrases = latest;
                }
                () = clock.sleep_until(wake_at) => {}
            }
        }
        reader.speech(Some(since)).await.0
    }
}
