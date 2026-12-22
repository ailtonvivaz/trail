//! The network event stream's writer order: responses go out by `sequence`, an early one waits for
//! the gap before it, and the end of the stream, by a terminal response, a failed write or
//! `finish`, refuses whatever still waits.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use futures_util::FutureExt;
use tokio::sync::Semaphore;
use trail_daemon::transport::DaemonNetworkEventOutboundSequencer;
use trail_daemon::wire::DaemonNetworkEventWireResponse;

const WAIT: Duration = Duration::from_secs(10);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What the writer wrote, with each write waiting for a permit while `gated`.
#[derive(Clone, Default)]
struct Writes {
    written: Arc<Mutex<Vec<String>>>,
    started: Arc<Mutex<Vec<String>>>,
    gate: Option<Arc<Semaphore>>,
    failing: Arc<Mutex<Option<String>>>,
}

impl Writes {
    fn gated() -> Self {
        Self { gate: Some(Arc::new(Semaphore::new(0))), ..Self::default() }
    }

    fn release(&self, count: usize) {
        if let Some(gate) = &self.gate {
            gate.add_permits(count);
        }
    }

    /// The write of a text holding `marker` fails.
    fn fail_on(&self, marker: &str) {
        *lock(&self.failing) = Some(marker.to_owned());
    }

    fn written(&self) -> Vec<i64> {
        lock(&self.written).iter().map(|text| sequence_of(text)).collect()
    }

    async fn wait_until_started(&self, count: usize) {
        let waiting = async {
            while lock(&self.started).len() < count {
                tokio::task::yield_now().await;
            }
        };
        tokio::time::timeout(WAIT, waiting).await.expect("the write never started");
    }

    fn sequencer(&self) -> Arc<DaemonNetworkEventOutboundSequencer> {
        let writes = self.clone();
        Arc::new(DaemonNetworkEventOutboundSequencer::new(Box::new(move |text| {
            let writes = writes.clone();
            async move {
                lock(&writes.started).push(text.clone());
                if let Some(gate) = &writes.gate {
                    gate.acquire().await.expect("the gate closed").forget();
                }
                if lock(&writes.failing).as_ref().is_some_and(|marker| text.contains(marker.as_str())) {
                    return Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "the peer went away"));
                }
                lock(&writes.written).push(text);
                Ok(())
            }
            .boxed()
        })))
    }
}

/// Lets every spawned send run up to where it waits: the test runtime runs one task at a time.
async fn settle() {
    for _ in 0..16 {
        tokio::task::yield_now().await;
    }
}

fn sequence_of(text: &str) -> i64 {
    let value: serde_json::Value = serde_json::from_str(text).unwrap();
    value["sequence"].as_i64().unwrap()
}

fn response(sequence: i64) -> DaemonNetworkEventWireResponse {
    DaemonNetworkEventWireResponse {
        text: format!(r#"{{"sequence":{sequence},"type":"network.events.event"}}"#),
        terminal: false,
    }
}

fn terminal(sequence: i64) -> DaemonNetworkEventWireResponse {
    DaemonNetworkEventWireResponse {
        text: format!(r#"{{"sequence":{sequence},"type":"network.events.closed"}}"#),
        terminal: true,
    }
}

#[tokio::test]
async fn responses_in_order_are_written_as_they_come() {
    let writes = Writes::default();
    let sequencer = writes.sequencer();
    for sequence in 1..=3 {
        assert!(sequencer.send(response(sequence)).await.unwrap());
    }
    assert_eq!(writes.written(), [1, 2, 3]);
}

#[tokio::test]
async fn an_early_response_waits_for_the_one_before_it() {
    let writes = Writes::default();
    let sequencer = writes.sequencer();
    let early = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(response(2)).await }
    });
    settle().await;
    assert!(!early.is_finished());
    assert!(writes.written().is_empty());

    assert!(sequencer.send(response(1)).await.unwrap());
    assert!(tokio::time::timeout(WAIT, early).await.unwrap().unwrap().unwrap());
    assert_eq!(writes.written(), [1, 2]);
}

#[tokio::test]
async fn a_response_already_written_writing_or_waiting_is_refused() {
    let writes = Writes::gated();
    let sequencer = writes.sequencer();
    let first = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(response(1)).await }
    });
    writes.wait_until_started(1).await;
    // The one being written.
    assert!(!sequencer.send(response(1)).await.unwrap());
    let waiting = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(response(3)).await }
    });
    settle().await;
    // The one waiting.
    assert!(!sequencer.send(response(3)).await.unwrap());

    writes.release(1);
    assert!(first.await.unwrap().unwrap());
    // One already written.
    assert!(!sequencer.send(response(1)).await.unwrap());
    writes.release(2);
    assert!(sequencer.send(response(2)).await.unwrap());
    assert!(waiting.await.unwrap().unwrap());
    assert_eq!(writes.written(), [1, 2, 3]);
}

#[tokio::test]
async fn a_text_without_a_sequence_is_refused() {
    let writes = Writes::default();
    let sequencer = writes.sequencer();
    let unsequenced =
        DaemonNetworkEventWireResponse { text: r#"{"type":"network.events.event"}"#.to_owned(), terminal: false };
    assert!(!sequencer.send(unsequenced).await.unwrap());
    let garbled = DaemonNetworkEventWireResponse { text: "not json".to_owned(), terminal: false };
    assert!(!sequencer.send(garbled).await.unwrap());
    assert!(sequencer.send(response(1)).await.unwrap());
    assert_eq!(writes.written(), [1]);
}

#[tokio::test]
async fn no_more_than_eight_responses_wait_for_a_gap() {
    let writes = Writes::default();
    let sequencer = writes.sequencer();
    let mut waiting = Vec::new();
    for sequence in 2..=9 {
        let sequencer = sequencer.clone();
        waiting.push(tokio::spawn(async move { sequencer.send(response(sequence)).await }));
    }
    // Each waiting send takes its place before the ninth comes.
    settle().await;
    assert!(waiting.iter().all(|task| !task.is_finished()));
    // Refused at once: a ninth that waited would never come back.
    let ninth = sequencer.send(response(10)).now_or_never().expect("a ninth response waits for the gap");
    assert!(!ninth.unwrap());

    assert!(sequencer.send(response(1)).await.unwrap());
    for task in waiting {
        assert!(tokio::time::timeout(WAIT, task).await.unwrap().unwrap().unwrap());
    }
    assert_eq!(writes.written(), (1..=9).collect::<Vec<_>>());
}

#[tokio::test]
async fn a_terminal_response_ends_the_stream_and_refuses_what_waits_after_it() {
    let writes = Writes::gated();
    let sequencer = writes.sequencer();
    let closing = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(terminal(1)).await }
    });
    writes.wait_until_started(1).await;
    let after = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(response(2)).await }
    });
    settle().await;

    writes.release(1);
    assert!(closing.await.unwrap().unwrap());
    assert!(!tokio::time::timeout(WAIT, after).await.unwrap().unwrap().unwrap());
    assert!(!sequencer.send(response(2)).await.unwrap());
    assert_eq!(writes.written(), [1]);
}

#[tokio::test]
async fn a_terminal_response_that_waited_for_its_gap_also_ends_the_stream() {
    let writes = Writes::default();
    let sequencer = writes.sequencer();
    let closing = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(terminal(2)).await }
    });
    let after = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(response(3)).await }
    });
    settle().await;
    assert!(sequencer.send(response(1)).await.unwrap());
    assert!(tokio::time::timeout(WAIT, closing).await.unwrap().unwrap().unwrap());
    assert!(!tokio::time::timeout(WAIT, after).await.unwrap().unwrap().unwrap());
    assert_eq!(writes.written(), [1, 2]);
}

#[tokio::test]
async fn a_failed_write_comes_back_as_the_error_and_ends_the_stream() {
    let writes = Writes::default();
    writes.fail_on("\"sequence\":1,");
    let sequencer = writes.sequencer();
    let waiting = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(response(2)).await }
    });
    settle().await;
    let failure = sequencer.send(response(1)).await.unwrap_err();
    assert_eq!(failure.kind(), std::io::ErrorKind::BrokenPipe);
    assert!(!tokio::time::timeout(WAIT, waiting).await.unwrap().unwrap().unwrap());
    assert!(!sequencer.send(response(1)).await.unwrap());
    assert!(writes.written().is_empty());
}

#[tokio::test]
async fn a_failed_write_of_a_response_that_waited_reaches_the_sender_that_drained_it() {
    let writes = Writes::default();
    writes.fail_on("\"sequence\":2,");
    let sequencer = writes.sequencer();
    let waiting = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(response(2)).await }
    });
    let behind = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(response(3)).await }
    });
    settle().await;
    let failure = sequencer.send(response(1)).await.unwrap_err();
    assert_eq!(failure.kind(), std::io::ErrorKind::BrokenPipe);
    assert!(!tokio::time::timeout(WAIT, waiting).await.unwrap().unwrap().unwrap());
    assert!(!tokio::time::timeout(WAIT, behind).await.unwrap().unwrap().unwrap());
    assert_eq!(writes.written(), [1]);
}

#[tokio::test]
async fn finish_refuses_what_waits_and_what_comes_later() {
    let writes = Writes::default();
    let sequencer = writes.sequencer();
    let waiting = tokio::spawn({
        let sequencer = sequencer.clone();
        async move { sequencer.send(response(2)).await }
    });
    settle().await;
    sequencer.finish();
    sequencer.finish();
    assert!(!tokio::time::timeout(WAIT, waiting).await.unwrap().unwrap().unwrap());
    assert!(!sequencer.send(response(1)).await.unwrap());
    assert!(writes.written().is_empty());
}
