//! Keeps a network event stream's messages in wire order when its control reader and its event
//! producer reach the writer out of order.

use std::collections::BTreeMap;
use std::sync::{Mutex, MutexGuard, PoisonError};

use futures_util::future::BoxFuture;
use serde::Deserialize;
use tokio::sync::oneshot;

use crate::wire::DaemonNetworkEventWireResponse;

/// Writes one text message; a failure ends the stream.
pub type DaemonNetworkEventWriter = Box<dyn Fn(String) -> BoxFuture<'static, std::io::Result<()>> + Send + Sync>;

#[derive(Deserialize)]
struct Envelope {
    sequence: i64,
}

struct Pending {
    response: DaemonNetworkEventWireResponse,
    written: oneshot::Sender<bool>,
}

struct SequencerState {
    next_sequence: i64,
    writing_sequence: Option<i64>,
    pending: BTreeMap<i64, Pending>,
    terminal: bool,
}

/// Writes responses in their `sequence` order, holding a few that arrive early.
pub struct DaemonNetworkEventOutboundSequencer {
    writer: DaemonNetworkEventWriter,
    state: Mutex<SequencerState>,
}

impl DaemonNetworkEventOutboundSequencer {
    const MAXIMUM_PENDING_RESPONSES: usize = 8;

    pub fn new(writer: DaemonNetworkEventWriter) -> Self {
        Self {
            writer,
            state: Mutex::new(SequencerState {
                next_sequence: 1,
                writing_sequence: None,
                pending: BTreeMap::new(),
                terminal: false,
            }),
        }
    }

    fn state(&self) -> MutexGuard<'_, SequencerState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Writes `response` once every earlier one is written. False when the stream has ended, or
    /// the response is out of sequence or one too many waits; the writer's failure ends the stream
    /// and comes back as the error.
    pub async fn send(&self, response: DaemonNetworkEventWireResponse) -> std::io::Result<bool> {
        let waiting = {
            let mut state = self.state();
            let sequence = match serde_json::from_str::<Envelope>(&response.text) {
                Ok(Envelope { sequence }) if !state.terminal => sequence,
                _ => return Ok(false),
            };
            if sequence < state.next_sequence
                || Some(sequence) == state.writing_sequence
                || state.pending.contains_key(&sequence)
            {
                return Ok(false);
            }
            if sequence != state.next_sequence || state.writing_sequence.is_some() {
                if state.pending.len() >= Self::MAXIMUM_PENDING_RESPONSES {
                    return Ok(false);
                }
                let (written, waiting) = oneshot::channel();
                state.pending.insert(sequence, Pending { response, written });
                Ok(waiting)
            } else {
                state.writing_sequence = Some(sequence);
                Err(response)
            }
        };
        let response = match waiting {
            Ok(waiting) => return Ok(waiting.await.unwrap_or(false)),
            Err(response) => response,
        };

        if let Err(error) = (self.writer)(response.text.clone()).await {
            let mut state = self.state();
            state.writing_sequence = None;
            Self::reject_pending(&mut state);
            state.terminal = true;
            return Err(error);
        }
        {
            let mut state = self.state();
            state.writing_sequence = None;
            state.next_sequence += 1;
            if response.terminal {
                state.terminal = true;
                Self::reject_pending(&mut state);
                return Ok(true);
            }
        }
        self.drain_contiguous().await?;
        Ok(true)
    }

    /// Ends the stream: every response still waiting is refused.
    pub fn finish(&self) {
        let mut state = self.state();
        if state.terminal {
            return;
        }
        state.terminal = true;
        Self::reject_pending(&mut state);
    }

    async fn drain_contiguous(&self) -> std::io::Result<()> {
        loop {
            let item = {
                let mut state = self.state();
                let next = state.next_sequence;
                let Some(item) = state.pending.remove(&next) else { return Ok(()) };
                state.writing_sequence = Some(next);
                item
            };
            let written = (self.writer)(item.response.text.clone()).await;
            let mut state = self.state();
            state.writing_sequence = None;
            if let Err(error) = written {
                let _ = item.written.send(false);
                Self::reject_pending(&mut state);
                state.terminal = true;
                return Err(error);
            }
            state.next_sequence += 1;
            let _ = item.written.send(true);
            if item.response.terminal {
                state.terminal = true;
                Self::reject_pending(&mut state);
                return Ok(());
            }
        }
    }

    fn reject_pending(state: &mut SequencerState) {
        for (_, item) in std::mem::take(&mut state.pending) {
            let _ = item.written.send(false);
        }
    }
}
