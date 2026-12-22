//! VoiceOver read once, then only when the device pushes `cache.vot`. Fakes only.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::FutureExt;
use trail_ios_device_contracts::*;

use crate::*;

#[derive(Default)]
struct Channel {
    closed: AtomicUsize,
}

#[async_trait]
impl IosDeviceChannel for Channel {
    async fn close(&self) -> Result<(), IosDeviceServiceFailure> {
        self.closed.fetch_add(1, Ordering::SeqCst);
        Ok(())
    }
}

/// The device side: what `getvoiceover` answers, how many reads and opens happened, and the
/// notification push.
#[derive(Default)]
struct State {
    enabled: bool,
    fail_reads: bool,
    fail_open: bool,
    reads: usize,
    opens: usize,
    handler: Option<IosDeviceChannelEventHandler>,
}

#[derive(Default)]
struct Device {
    state: Mutex<State>,
    channel: Arc<Channel>,
}

impl Device {
    fn reads(&self) -> usize {
        self.state.lock().unwrap().reads
    }

    fn opens(&self) -> usize {
        self.state.lock().unwrap().opens
    }

    fn set(&self, change: impl FnOnce(&mut State)) {
        change(&mut self.state.lock().unwrap());
    }

    fn push(&self, event: IosDeviceChannelEvent) {
        let handler = self.state.lock().unwrap().handler.clone();
        if let Some(handler) = handler {
            handler(event);
        }
    }

    /// What the generation's thread does when the device posts `cache.vot`.
    fn notify(&self) {
        self.push(IosDeviceChannelEvent::Element(br#"{"name":"com.apple.accessibility.cache.vot"}"#.to_vec()));
    }

    fn end(&self) {
        self.push(IosDeviceChannelEvent::Ended(None));
    }
}

fn observation(device: &Arc<Device>) -> IosDeviceVoiceOverObservation {
    let reading = device.clone();
    let opening = device.clone();
    IosDeviceVoiceOverObservation::new(
        "udid",
        Arc::new(move || {
            let outcome = {
                let mut state = reading.state.lock().unwrap();
                state.reads += 1;
                if state.fail_reads {
                    Err(IosDeviceServiceFailure::Other("read failed".into()))
                } else {
                    Ok(state.enabled)
                }
            };
            async move { outcome }.boxed()
        }),
        Arc::new(move |handler| {
            let outcome = {
                let mut state = opening.state.lock().unwrap();
                state.opens += 1;
                if state.fail_open {
                    Err(IosDeviceServiceFailure::Unsupported("no notifications".into()))
                } else {
                    state.handler = Some(handler);
                    Ok(opening.channel.clone() as Arc<dyn IosDeviceChannel>)
                }
            };
            async move { outcome }.boxed()
        }),
    )
}

async fn eventually(condition: impl Fn() -> bool) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while !condition() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .unwrap();
}

async fn pause() {
    tokio::time::sleep(Duration::from_millis(50)).await;
}

#[tokio::test]
async fn first_use_opens_the_channel_and_reads_once() {
    let device = Arc::new(Device::default());
    device.set(|state| state.enabled = true);
    let observation = observation(&device);
    for _ in 0..3 {
        assert_eq!(observation.current().await, Some(true));
    }
    assert_eq!(device.reads(), 1);
    assert_eq!(device.opens(), 1);
}

#[tokio::test]
async fn a_notification_triggers_exactly_one_read_and_the_next_answer_follows_it() {
    let device = Arc::new(Device::default());
    let observation = observation(&device);
    assert_eq!(observation.current().await, Some(false));
    device.set(|state| state.enabled = true);
    device.notify();
    eventually(|| device.reads() == 2).await;
    // The read is counted before its answer is applied: wait for the answer, not the counter.
    let mut answer = observation.current().await;
    for _ in 0..200 {
        if answer == Some(true) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
        answer = observation.current().await;
    }
    assert_eq!(answer, Some(true));
    pause().await;
    assert_eq!(device.reads(), 2);
}

#[tokio::test]
async fn without_a_notification_the_answer_stays_cached() {
    let device = Arc::new(Device::default());
    let observation = observation(&device);
    observation.current().await;
    device.set(|state| state.enabled = true);
    for _ in 0..5 {
        observation.current().await;
    }
    pause().await;
    assert_eq!(device.reads(), 1);
    assert_eq!(observation.current().await, Some(false));
}

#[tokio::test]
async fn a_failed_read_answers_none_and_the_next_use_reads_again() {
    let device = Arc::new(Device::default());
    device.set(|state| state.fail_reads = true);
    let observation = observation(&device);
    assert_eq!(observation.current().await, None);
    assert_eq!(device.reads(), 1);
    device.set(|state| {
        state.fail_reads = false;
        state.enabled = true;
    });
    assert_eq!(observation.current().await, Some(true));
    assert_eq!(device.reads(), 2);
}

#[tokio::test]
async fn a_failed_read_after_a_notification_leaves_the_answer_unknown() {
    let device = Arc::new(Device::default());
    let observation = observation(&device);
    observation.current().await;
    device.set(|state| state.fail_reads = true);
    device.notify();
    eventually(|| device.reads() == 2).await;
    pause().await;
    device.set(|state| {
        state.fail_reads = false;
        state.enabled = true;
    });
    assert_eq!(observation.current().await, Some(true));
    assert_eq!(device.reads(), 3);
}

#[tokio::test]
async fn write_through_updates_the_answer_without_reading() {
    let device = Arc::new(Device::default());
    let observation = observation(&device);
    assert_eq!(observation.current().await, Some(false));
    observation.record(true);
    assert_eq!(observation.current().await, Some(true));
    observation.record(false);
    assert_eq!(observation.current().await, Some(false));
    assert_eq!(device.reads(), 1);
}

#[tokio::test]
async fn a_change_signals_once_and_the_same_value_does_not() {
    let device = Arc::new(Device::default());
    let observation = observation(&device);
    observation.current().await;
    let mut changes = observation.changes().await;
    let seen = Arc::new(AtomicUsize::new(0));
    let counter = seen.clone();
    let task = trail_base::OwnedTask::spawn(async move {
        while changes.next().await.is_some() {
            counter.fetch_add(1, Ordering::SeqCst);
        }
    });
    observation.record(false);
    pause().await;
    assert_eq!(seen.load(Ordering::SeqCst), 0);
    observation.record(true);
    eventually(|| seen.load(Ordering::SeqCst) == 1).await;
    drop(task);
}

#[tokio::test]
async fn the_channel_ending_makes_the_answer_unknown_and_the_next_use_reopens_it() {
    let device = Arc::new(Device::default());
    let observation = observation(&device);
    observation.current().await;
    device.end();
    device.set(|state| state.enabled = true);
    assert_eq!(observation.current().await, Some(true));
    assert_eq!(device.opens(), 2);
    assert_eq!(device.reads(), 2);
}

#[tokio::test]
async fn a_channel_that_cannot_open_is_read_on_every_use() {
    let device = Arc::new(Device::default());
    device.set(|state| state.fail_open = true);
    let observation = observation(&device);
    assert_eq!(observation.current().await, Some(false));
    device.set(|state| state.enabled = true);
    assert_eq!(observation.current().await, Some(true));
    assert_eq!(device.reads(), 2);
}

#[tokio::test]
async fn close_closes_the_channel_and_ends_the_change_streams() {
    let device = Arc::new(Device::default());
    let observation = observation(&device);
    observation.current().await;
    let mut changes = observation.changes().await;
    observation.close().await;
    assert_eq!(device.channel.closed.load(Ordering::SeqCst), 1);
    assert!(changes.next().await.is_none());
}
