//! Puts a screen stream's text events in wire order before its writer's mailbox.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use serde::Deserialize;
use tokio::sync::oneshot;

use super::DaemonScreenStreamOutboundMailbox;
use crate::wire::DaemonScreenStreamOutbound;

#[derive(Deserialize)]
struct SequenceEnvelope {
    sequence: u64,
}

struct PendingText {
    message: DaemonScreenStreamOutbound,
    accepted: oneshot::Sender<bool>,
}

struct SequencerState {
    next_text_sequence: u64,
    in_flight_text_sequence: Option<u64>,
    pending_text: BTreeMap<u64, PendingText>,
}

/// Puts text events in their wire sequence before the one writer's mailbox.
///
/// Control and media statistics are independent producers. Each takes its sequence number in
/// order, but they can reach the mailbox in the opposite order; this closes that gap without a
/// task per frame.
pub struct DaemonScreenStreamOutboundSequencer {
    mailbox: Arc<DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>>,
    on_pending_text_sequence: Box<dyn Fn(u64) + Send + Sync>,
    state: Mutex<SequencerState>,
}

impl DaemonScreenStreamOutboundSequencer {
    const MAXIMUM_PENDING_TEXT_COUNT: usize = 2;

    pub fn new(
        mailbox: Arc<DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>>,
        on_pending_text_sequence: impl Fn(u64) + Send + Sync + 'static,
    ) -> Self {
        Self {
            mailbox,
            on_pending_text_sequence: Box::new(on_pending_text_sequence),
            state: Mutex::new(SequencerState {
                next_text_sequence: 1,
                in_flight_text_sequence: None,
                pending_text: BTreeMap::new(),
            }),
        }
    }

    fn state(&self) -> MutexGuard<'_, SequencerState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Sends `message`; a text event waits for the ones before it. False when the mailbox refused
    /// it, or a text event is out of sequence or one too many waits.
    pub async fn send(&self, message: DaemonScreenStreamOutbound) -> bool {
        let DaemonScreenStreamOutbound::Text { text, .. } = &message else {
            return self.mailbox.send(message).await;
        };
        let Ok(SequenceEnvelope { sequence }) = serde_json::from_str::<SequenceEnvelope>(text) else {
            return false;
        };
        let ready = {
            let mut state = self.state();
            if sequence < state.next_text_sequence
                || Some(sequence) == state.in_flight_text_sequence
                || state.pending_text.contains_key(&sequence)
            {
                return false;
            }
            if sequence != state.next_text_sequence || state.in_flight_text_sequence.is_some() {
                if state.pending_text.len() >= Self::MAXIMUM_PENDING_TEXT_COUNT {
                    return false;
                }
                let (accepted, waiting) = oneshot::channel();
                state.pending_text.insert(sequence, PendingText { message, accepted });
                Err(waiting)
            } else {
                state.in_flight_text_sequence = Some(sequence);
                Ok(message)
            }
        };
        let message = match ready {
            Ok(message) => message,
            Err(waiting) => {
                (self.on_pending_text_sequence)(sequence);
                return waiting.await.unwrap_or(false);
            }
        };

        let accepted = self.mailbox.send(message).await;
        {
            let mut state = self.state();
            state.in_flight_text_sequence = None;
            if !accepted {
                Self::reject_pending_text(&mut state);
                return false;
            }
            state.next_text_sequence += 1;
        }
        self.drain_contiguous_text().await;
        true
    }

    pub fn pending_text_sequences(&self) -> Vec<u64> {
        self.state().pending_text.keys().copied().collect()
    }

    /// Releases the events waiting for a gap, then aborts the writer's mailbox.
    pub fn abort(&self) {
        Self::reject_pending_text(&mut self.state());
        self.mailbox.abort();
    }

    async fn drain_contiguous_text(&self) {
        loop {
            let pending = {
                let mut state = self.state();
                let next = state.next_text_sequence;
                let Some(pending) = state.pending_text.remove(&next) else { return };
                state.in_flight_text_sequence = Some(next);
                pending
            };
            let accepted = self.mailbox.send(pending.message).await;
            let mut state = self.state();
            state.in_flight_text_sequence = None;
            let _ = pending.accepted.send(accepted);
            if !accepted {
                Self::reject_pending_text(&mut state);
                return;
            }
            state.next_text_sequence += 1;
        }
    }

    fn reject_pending_text(state: &mut SequencerState) {
        for (_, pending) in std::mem::take(&mut state.pending_text) {
            let _ = pending.accepted.send(false);
        }
    }
}
