//! Pushes the device catalog whenever a device appears, leaves or changes state.

use std::fmt;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use futures_util::future::BoxFuture;
use tokio::sync::Notify;
use trail_base::{Buffering, ContinuousRuntimeClock, EventStream, OwnedTask, SharedClock, Yielded, event_stream};
use trail_device::DeviceDiscoverySnapshot;
use trail_stream::RuntimeLifecycleTransition;

use crate::{DaemonDeviceCatalogChanges, DaemonSessionObservationSignalSink};

pub type ReadDevices = Arc<dyn Fn() -> BoxFuture<'static, DeviceDiscoverySnapshot> + Send + Sync>;

pub struct DaemonDeviceObservationSubscription {
    pub initial: DeviceDiscoverySnapshot,
    pub updates: EventStream<DeviceDiscoverySnapshot>,
    reader: OwnedTask<()>,
    relays: Vec<OwnedTask<()>>,
}

impl fmt::Debug for DaemonDeviceObservationSubscription {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DaemonDeviceObservationSubscription").field("devices", &self.initial.devices.len()).finish()
    }
}

impl DaemonDeviceObservationSubscription {
    /// Stops the watches and returns once no discovery of this subscription runs any more.
    /// Dropping the subscription stops them too, without the wait.
    pub async fn close(self) {
        drop(self.relays);
        self.reader.cancel();
        self.reader.value().await;
    }
}

#[derive(Debug, Clone, Copy)]
pub struct DaemonDeviceObservationTiming {
    /// How long a signal waits for the rest of its burst before discovery runs.
    pub settle: Duration,
    /// Discovery runs at least this often with no signal at all.
    pub safety_reread: Duration,
}

impl Default for DaemonDeviceObservationTiming {
    fn default() -> Self {
        Self { settle: Duration::from_millis(150), safety_reread: Duration::from_secs(30) }
    }
}

/// Pushes the device catalog whenever a device appears, leaves, or changes state, wherever the
/// change came from: Trail itself, another client, `simctl`, Xcode or `adb`. Discovery runs once on
/// open, then only when something says the catalog may have changed: a host signal
/// (`DaemonDeviceCatalogChanges`) or a Session changing phase. A burst of signals (a boot rewrites
/// several plists) settles into one discovery. A long safety interval re-reads anyway, for a change
/// no signal reported (a watch that missed an event, an adb server that is down).
#[derive(Clone)]
pub struct DaemonDeviceObservationSource {
    read: ReadDevices,
    catalog_changes: DaemonDeviceCatalogChanges,
    signal_sink: Arc<DaemonSessionObservationSignalSink>,
    timing: DaemonDeviceObservationTiming,
    clock: SharedClock,
}

impl DaemonDeviceObservationSource {
    pub fn new(
        read: ReadDevices,
        catalog_changes: DaemonDeviceCatalogChanges,
        signal_sink: Arc<DaemonSessionObservationSignalSink>,
    ) -> Self {
        Self {
            read,
            catalog_changes,
            signal_sink,
            timing: DaemonDeviceObservationTiming::default(),
            clock: ContinuousRuntimeClock::shared(),
        }
    }

    #[must_use]
    pub fn with_timing(mut self, timing: DaemonDeviceObservationTiming, clock: SharedClock) -> Self {
        self.timing = timing;
        self.clock = clock;
        self
    }

    pub async fn open(&self) -> DaemonDeviceObservationSubscription {
        // Only a Session changing phase can change what the catalog says of a device. A lease or a
        // claim is taken and released by every operation: reading them as "the catalog may have
        // changed" would run a whole discovery per operation.
        let mut lifecycle = self.signal_sink.signals(may_change_catalog);
        // The watches start before the first read, so a change while it runs is not lost.
        let mut host_changes = self.catalog_changes.open();
        let initial = (self.read)().await;
        let (sender, updates) = event_stream(Buffering::Newest(1));
        let pending = Arc::new(PendingRead::default());

        let (clock, safety, requests) = (self.clock.clone(), self.timing.safety_reread, pending.clone());
        let mut relays = vec![OwnedTask::spawn(async move {
            loop {
                clock.sleep_for(safety).await;
                requests.request();
            }
        })];
        let requests = pending.clone();
        relays.push(OwnedTask::spawn(async move {
            while lifecycle.next().await.is_some() {
                requests.request();
            }
        }));
        let requests = pending.clone();
        relays.push(OwnedTask::spawn(async move {
            while host_changes.next().await.is_some() {
                requests.request();
            }
        }));

        let (read, clock, settle) = (self.read.clone(), self.clock.clone(), self.timing.settle);
        let mut previous = observable(&initial);
        let reader = OwnedTask::spawn(async move {
            loop {
                pending.wait().await;
                // The rest of the burst lands while this waits and asks for nothing more: the
                // request is still pending until it is taken below.
                clock.sleep_for(settle).await;
                pending.take();
                let snapshot = read().await;
                let observed = observable(&snapshot);
                if observed == previous {
                    continue;
                }
                previous = observed;
                if matches!(sender.send(snapshot), Yielded::Terminated(_)) {
                    break;
                }
            }
        });
        DaemonDeviceObservationSubscription { initial, updates, reader, relays }
    }
}

pub(crate) fn may_change_catalog(transition: &RuntimeLifecycleTransition) -> bool {
    match transition {
        RuntimeLifecycleTransition::Session { .. }
        | RuntimeLifecycleTransition::QuarantineRecoveryStarted
        | RuntimeLifecycleTransition::QuarantineRecoveryFinished => true,
        RuntimeLifecycleTransition::LeaseAcquired
        | RuntimeLifecycleTransition::LeaseReleased
        | RuntimeLifecycleTransition::LeaseReleaseStale
        | RuntimeLifecycleTransition::ClaimAcquired
        | RuntimeLifecycleTransition::ClaimReleased => false,
    }
}

/// What a viewer sees of the catalog: everything except the observation clock, which changes on
/// every read.
fn observable(snapshot: &DeviceDiscoverySnapshot) -> DeviceDiscoverySnapshot {
    let mut observable = snapshot.clone();
    for device in &mut observable.devices {
        device.observed_monotonic_nanoseconds = 0;
    }
    observable
}

/// One discovery owed, however many signals asked for it: a request wakes the reader only when none
/// is pending; the reader takes the request just before it reads, so a signal that lands during the
/// read asks for the next one.
#[derive(Default)]
struct PendingRead {
    pending: AtomicBool,
    wakeup: Notify,
}

impl PendingRead {
    fn request(&self) {
        if !self.pending.swap(true, Ordering::AcqRel) {
            self.wakeup.notify_one();
        }
    }

    async fn wait(&self) {
        self.wakeup.notified().await;
    }

    fn take(&self) {
        self.pending.store(false, Ordering::Release);
    }
}
