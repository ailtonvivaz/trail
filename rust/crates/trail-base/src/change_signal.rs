use crate::stream::{Buffering, EventSender, EventStream, event_stream};
use crate::task::OwnedTask;
use std::collections::HashMap;
use std::hash::Hash;
use std::sync::{Arc, Mutex, MutexGuard};

struct Observer<K> {
    /// `None` observes every key.
    key: Option<K>,
    sender: EventSender<()>,
}

struct State<K> {
    next_id: u64,
    observers: HashMap<u64, Observer<K>>,
}

/// A broadcast of "something changed" for state that lives inside the daemon (a controller's own
/// entries, a session table), so an observer re-reads on the change instead of on a timer.
///
/// Many observers may listen at once, each through its own stream; a stream holds at most one
/// pending wake-up, so a burst of changes is one wake-up per observer. A signal carries no value:
/// the observer reads the state again. Dropping the stream removes the observer.
pub struct ChangeSignal<K>(Arc<Mutex<State<K>>>);

impl<K> Clone for ChangeSignal<K> {
    fn clone(&self) -> Self {
        Self(self.0.clone())
    }
}

impl<K> Default for ChangeSignal<K> {
    fn default() -> Self {
        Self(Arc::new(Mutex::new(State { next_id: 0, observers: HashMap::new() })))
    }
}

fn lock<K>(state: &Mutex<State<K>>) -> MutexGuard<'_, State<K>> {
    state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

impl<K: Eq + Hash + Clone + Send + 'static> ChangeSignal<K> {
    pub fn new() -> Self {
        Self::default()
    }

    /// A stream that yields after each change of `key`, or of any key when it is `None`.
    pub fn changes(&self, key: Option<K>) -> EventStream<()> {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        let id = {
            let mut state = lock(&self.0);
            state.next_id += 1;
            let id = state.next_id;
            state.observers.insert(id, Observer { key, sender: sender.clone() });
            id
        };
        let state = Arc::downgrade(&self.0);
        sender.on_termination(move |_| {
            if let Some(state) = state.upgrade() {
                // The sender this removes is dropped after the lock: dropping it touches the stream.
                let removed = lock(&state).observers.remove(&id);
                drop(removed);
            }
        });
        stream
    }

    /// Tells the observers of `key`, and those of every key, that it changed.
    pub fn notify(&self, key: &K) {
        self.send(|observer| observer.key.as_ref().is_none_or(|observed| observed == key));
    }

    /// Tells every observer, whatever its key.
    pub fn notify_all(&self) {
        self.send(|_| true);
    }

    pub fn observer_count(&self) -> usize {
        lock(&self.0).observers.len()
    }

    fn send(&self, wants: impl Fn(&Observer<K>) -> bool) {
        let targets: Vec<EventSender<()>> = lock(&self.0)
            .observers
            .values()
            .filter(|observer| wants(observer))
            .map(|observer| observer.sender.clone())
            .collect();
        for target in targets {
            target.send(());
        }
    }
}

/// One stream that yields when any of `streams` does. It ends only when its consumer drops it: a
/// source that ends leaves the others, and the observer's safety interval, in charge.
pub fn merged_signals(streams: Vec<EventStream<()>>) -> EventStream<()> {
    let (sender, merged) = event_stream(Buffering::Newest(1));
    let relays: Vec<OwnedTask<()>> = streams
        .into_iter()
        .map(|mut stream| {
            let sender = sender.clone();
            OwnedTask::spawn(async move {
                while stream.next().await.is_some() {
                    sender.send(());
                }
            })
        })
        .collect();
    // An empty list also means a quiet subscription. Keep one producer until the consumer
    // leaves so neither zero sources nor their last termination starts a reconnect loop.
    let lifetime = sender.clone();
    sender.on_termination(move |_| drop((relays, lifetime)));
    merged
}

/// `stream`'s first signal, then the end: an observer that reopens its source when it ends opens
/// the real one again at once.
pub fn ending_after_first(mut stream: EventStream<()>) -> EventStream<()> {
    let (sender, once) = event_stream(Buffering::Newest(1));
    let relayed = sender.clone();
    let relay = OwnedTask::spawn(async move {
        if stream.next().await.is_some() {
            relayed.send(());
        }
        relayed.finish();
    });
    sender.on_termination(move |_| drop(relay));
    once
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn an_observer_hears_its_key_and_a_burst_is_one_wake_up() {
        let signal = ChangeSignal::new();
        let mut one = signal.changes(Some("one"));
        let mut any = signal.changes(None);
        signal.notify(&"two");
        signal.notify(&"one");
        signal.notify(&"one");
        assert_eq!(one.next().await, Some(()));
        assert_eq!(one.try_next(), None);
        assert_eq!(any.next().await, Some(()));
        assert_eq!(any.try_next(), None);
        signal.notify_all();
        assert_eq!((one.next().await, any.next().await), (Some(()), Some(())));
    }

    #[test]
    fn a_dropped_stream_leaves_no_observer() {
        let signal = ChangeSignal::<u8>::new();
        let first = signal.changes(None);
        let second = signal.changes(Some(1));
        assert_eq!(signal.observer_count(), 2);
        drop(first);
        assert_eq!(signal.observer_count(), 1);
        drop(second);
        assert_eq!(signal.observer_count(), 0);
    }

    #[tokio::test]
    async fn a_merge_without_active_sources_stays_open_until_dropped() {
        let (ended, ending) = event_stream(Buffering::Newest(1));
        ended.finish();
        for mut merged in [merged_signals(Vec::new()), merged_signals(vec![ending])] {
            tokio::task::yield_now().await;
            tokio::select! {
                biased;
                value = merged.next() => panic!("the quiet signal returned {value:?}"),
                () = std::future::ready(()) => {}
            }
        }
    }

    #[tokio::test]
    async fn a_merge_survives_a_source_that_ends_and_releases_every_source_when_dropped() {
        let signal = ChangeSignal::<u8>::new();
        let (ended, ending) = event_stream(Buffering::Newest(1));
        let mut merged = merged_signals(vec![ending, signal.changes(None)]);
        ended.send(());
        assert_eq!(merged.next().await, Some(()));
        ended.finish();
        signal.notify_all();
        assert_eq!(merged.next().await, Some(()));
        drop(merged);
        while signal.observer_count() > 0 {
            tokio::task::yield_now().await;
        }
    }

    #[tokio::test]
    async fn ending_after_the_first_signal_ends_the_stream() {
        let signal = ChangeSignal::<u8>::new();
        let mut once = ending_after_first(signal.changes(None));
        signal.notify_all();
        assert_eq!(once.next().await, Some(()));
        assert_eq!(once.next().await, None);
    }
}
