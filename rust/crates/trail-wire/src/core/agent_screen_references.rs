//! The element references (`e23`) of the last screen shown to an agent, per device.
//!
//! A snapshot numbers its elements for the reader (`e23 button "Pay"`). The number is the
//! element's position in the tree that snapshot came from, so it means the same element only while
//! the screen stays as it was. Each time the daemon hands an agent a screen it keeps what those
//! numbers named: the element's stable identity. A later request that points at `e23` is turned
//! into that identity and looked up in a fresh read, so an element that is gone is refused instead
//! of an unrelated one being touched.

use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::sync::{LazyLock, Mutex, PoisonError};

use trail_base::DeviceId;
use trail_runtime::{ObservationReference, PerceptionSnapshot, SessionClientKind};

/// Readers kept at once. Old clients can go away without notice; eviction makes references fail
/// closed.
const MAXIMUM_READERS: usize = 128;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AgentScreenReader {
    pub device_id: DeviceId,
    pub kind: SessionClientKind,
    pub instance_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentScreenReference {
    pub stable_id: String,
    pub screen: ObservationReference,
}

tokio::task_local! {
    static READER: Option<AgentScreenReader>;
}

#[derive(Default)]
struct State {
    screens: HashMap<AgentScreenReader, (ObservationReference, HashMap<String, String>)>,
    order: VecDeque<AgentScreenReader>,
}

#[derive(Default)]
pub struct AgentScreenReferences {
    state: Mutex<State>,
}

impl AgentScreenReferences {
    /// The table the daemon records into and requests resolve against.
    pub fn shared() -> &'static Self {
        static SHARED: LazyLock<AgentScreenReferences> =
            LazyLock::new(AgentScreenReferences::default);
        &SHARED
    }

    /// Runs `work` for `reader`: `@eN` in the requests it maps resolves against what this reader
    /// was shown. It does not reach tasks `work` spawns.
    pub async fn with_reader<F: Future>(reader: Option<AgentScreenReader>, work: F) -> F::Output {
        READER.scope(reader, work).await
    }

    /// [`Self::with_reader`] for work that does not wait.
    pub fn with_reader_sync<T>(reader: Option<AgentScreenReader>, work: impl FnOnce() -> T) -> T {
        READER.sync_scope(reader, work)
    }

    /// The reader the current task answers, if any.
    pub fn reader() -> Option<AgentScreenReader> {
        READER.try_with(Clone::clone).ok().flatten()
    }

    /// `snapshot` is the screen as the agent was shown it (projected, so `node-N` is the `eN` it
    /// read).
    pub fn record(&self, snapshot: &PerceptionSnapshot, reader: &AgentScreenReader) {
        let references: HashMap<String, String> = snapshot
            .elements
            .iter()
            .filter(|element| element.element_id.starts_with("node-"))
            .map(|element| (element.element_id.clone(), element.stable_id.clone()))
            .collect();
        let mut state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        state.order.retain(|other| other != reader);
        if state.order.len() >= MAXIMUM_READERS
            && let Some(oldest) = state.order.pop_front()
        {
            state.screens.remove(&oldest);
        }
        state.order.push_back(reader.clone());
        state
            .screens
            .insert(reader.clone(), (snapshot.reference(), references));
    }

    pub fn resolve(
        &self,
        reference: &str,
        reader: &AgentScreenReader,
    ) -> Option<AgentScreenReference> {
        let identifier = Self::element_identifier(reference)?;
        let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let (screen, nodes) = state.screens.get(reader)?;
        let stable_id = nodes.get(&identifier)?;
        Some(AgentScreenReference {
            stable_id: stable_id.clone(),
            screen: screen.clone(),
        })
    }

    /// `e23` and `@e23` name the element `node-23`.
    pub fn element_identifier(reference: &str) -> Option<String> {
        let bare = reference.strip_prefix('@').unwrap_or(reference);
        let digits = bare.strip_prefix('e')?;
        (!digits.is_empty() && digits.chars().all(char::is_numeric))
            .then(|| format!("node-{digits}"))
    }
}
