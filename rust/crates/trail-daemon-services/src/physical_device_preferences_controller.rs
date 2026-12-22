//! The daemon-wide settings of physical devices and their push to the runtime.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use tokio::sync::OnceCell;
use trail_base::{Buffering, EventSender, EventStream, OwnedTask, TrailResult, event_stream};
use trail_device::{LocalNetworkIntent, WirelessOnPlugPolicy};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "physical-device-preferences");

/// Daemon-wide settings of physical devices (not per device).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PhysicalDevicePreferences {
    /// Plugging a device turns its Wi-Fi on through the cable. Off by default.
    #[serde(deserialize_with = "crate::text::null_as_default")]
    pub turn_on_wireless_when_plugged: bool,
    /// The user asked for something that needs Local Network (a Wi-Fi gesture) at least once: the
    /// Bonjour browse and the adb server's mDNS may run ([`LocalNetworkIntent`]). Not on the wire:
    /// no client sets it.
    #[serde(deserialize_with = "crate::text::null_as_default")]
    pub local_network_intent: bool,
}

#[async_trait]
pub trait PhysicalDevicePreferencesStoring: Send + Sync {
    async fn load(&self) -> PhysicalDevicePreferences;
    async fn save(&self, preferences: PhysicalDevicePreferences) -> TrailResult<()>;
}

#[derive(Default)]
struct State {
    preferences: PhysicalDevicePreferences,
    subscribers: Vec<EventSender<PhysicalDevicePreferences>>,
    intent_persistence: Option<OwnedTask<()>>,
}

struct Inner {
    store: Arc<dyn PhysicalDevicePreferencesStoring>,
    wireless_on_plug: Arc<WirelessOnPlugPolicy>,
    local_network: Arc<LocalNetworkIntent>,
    loaded: OnceCell<()>,
    state: Mutex<State>,
    /// Orders the saves, so one that started earlier never lands over a later one.
    saving: tokio::sync::Mutex<()>,
}

/// Reads and changes the physical device preferences, and pushes them to the runtime: the
/// [`WirelessOnPlugPolicy`] the iOS and Android adapters share. One place for the CLI, the Desktop
/// and the `physicalDevicePreferences` topic.
pub struct PhysicalDevicePreferencesController {
    inner: Arc<Inner>,
}

impl PhysicalDevicePreferencesController {
    pub fn new(
        store: Arc<dyn PhysicalDevicePreferencesStoring>,
        wireless_on_plug: Arc<WirelessOnPlugPolicy>,
        local_network: Arc<LocalNetworkIntent>,
    ) -> Self {
        Self {
            inner: Arc::new(Inner {
                store,
                wireless_on_plug,
                local_network,
                loaded: OnceCell::new(),
                state: Mutex::new(State::default()),
                saving: tokio::sync::Mutex::new(()),
            }),
        }
    }

    /// Reads the file once and applies it to the policy; later calls return the value in memory.
    pub async fn load(&self) -> PhysicalDevicePreferences {
        let inner = &self.inner;
        inner
            .loaded
            .get_or_init(|| async {
                let preferences = inner.store.load().await;
                inner.wireless_on_plug.set(preferences.turn_on_wireless_when_plugged);
                // Listen before restoring, so a gesture right after startup is never lost.
                let mut intent_changes = inner.local_network.changes();
                let weak = Arc::downgrade(inner);
                let task = OwnedTask::spawn(async move {
                    while let Some(granted) = intent_changes.next().await {
                        if granted && let Some(inner) = weak.upgrade() {
                            inner.persist_local_network_intent().await;
                        }
                    }
                });
                {
                    let mut state = inner.state();
                    state.preferences = preferences;
                    state.intent_persistence = Some(task);
                }
                inner.local_network.restore(preferences.local_network_intent);
            })
            .await;
        inner.state().preferences
    }

    pub async fn current(&self) -> PhysicalDevicePreferences {
        self.load().await
    }

    /// Saves first, then applies: a write that fails changes nothing.
    pub async fn set(&self, turn_on_wireless_when_plugged: bool) -> TrailResult<PhysicalDevicePreferences> {
        self.load().await;
        let inner = &self.inner;
        let _turn = inner.saving.lock().await;
        let before = inner.state().preferences;
        let mut updated = before;
        updated.turn_on_wireless_when_plugged = turn_on_wireless_when_plugged;
        if updated == before {
            return Ok(before);
        }
        inner.store.save(updated).await?;
        inner.state().preferences = updated;
        inner.wireless_on_plug.set(updated.turn_on_wireless_when_plugged);
        // Turning Wi-Fi on for plugged devices is itself the Wi-Fi gesture.
        if updated.turn_on_wireless_when_plugged {
            inner.local_network.grant();
        }
        let mut state = inner.state();
        state.subscribers.retain(|sender| !sender.is_terminated());
        for subscriber in &state.subscribers {
            subscriber.send(updated);
        }
        Ok(updated)
    }

    /// The current preferences at once, then each change.
    pub async fn changes(&self) -> EventStream<PhysicalDevicePreferences> {
        let first = self.load().await;
        let (sender, stream) = event_stream(Buffering::Newest(1));
        sender.send(first);
        let mut state = self.inner.state();
        state.subscribers.retain(|sender| !sender.is_terminated());
        state.subscribers.push(sender);
        stream
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// A gesture granted Local Network: remembers it so the next start browses without a new
    /// gesture.
    async fn persist_local_network_intent(&self) {
        let _turn = self.saving.lock().await;
        let mut updated = self.state().preferences;
        if updated.local_network_intent {
            return;
        }
        updated.local_network_intent = true;
        match self.store.save(updated).await {
            Ok(()) => self.state().preferences.local_network_intent = true,
            Err(error) => LOG.debug(
                "Local Network intent could not be saved",
                &[("error", LogValue::error(&error))],
            ),
        }
    }
}
