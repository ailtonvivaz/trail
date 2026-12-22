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

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use tokio::sync::watch;
    use trail_base::testing::FakeRuntimeClock;
    use trail_base::{ChangeSignal, DeviceId, DeviceNamespace};
    use trail_device::{
        DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceTransport, KnownDeviceMerge,
        KnownDeviceMergeInput, PhysicalDeviceConnection,
    };
    use trail_stream::NoopRuntimeLifecycleEventSink;

    use super::*;

    const MILLISECOND: u64 = 1_000_000;

    fn snapshot_of(device: DeviceDescriptor) -> DeviceDiscoverySnapshot {
        DeviceDiscoverySnapshot {
            devices: vec![device],
            diagnostics: Vec::new(),
            not_configured: Vec::new(),
            configuration_required: false,
        }
    }

    /// Each read returns the current state with a fresh observation clock, as discovery does.
    struct ScriptedDiscovery {
        observed: watch::Sender<DeviceObservedState>,
        reads: watch::Sender<u64>,
    }

    impl ScriptedDiscovery {
        fn new(state: DeviceObservedState) -> Arc<Self> {
            Arc::new(Self { observed: watch::Sender::new(state), reads: watch::Sender::new(0) })
        }

        fn reads(&self) -> u64 {
            *self.reads.borrow()
        }

        async fn wait_for_reads(&self, count: u64) {
            self.reads.subscribe().wait_for(|reads| *reads >= count).await.unwrap();
        }

        fn read(self: &Arc<Self>) -> ReadDevices {
            let discovery = self.clone();
            Arc::new(move || {
                let discovery = discovery.clone();
                Box::pin(async move {
                    discovery.reads.send_modify(|reads| *reads += 1);
                    let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "duo").unwrap();
                    let state = *discovery.observed.borrow();
                    let init = DeviceDescriptorInit::new(device_id, "iPhone Duo", "iOS Test", state, discovery.reads());
                    snapshot_of(DeviceDescriptor::new(init).unwrap())
                })
            })
        }
    }

    fn source(
        discovery: &Arc<ScriptedDiscovery>,
        changes: DaemonDeviceCatalogChanges,
        settle: Duration,
        safety_reread: Duration,
        clock: &Arc<FakeRuntimeClock>,
    ) -> DaemonDeviceObservationSource {
        let sink = Arc::new(DaemonSessionObservationSignalSink::new(Arc::new(NoopRuntimeLifecycleEventSink)));
        DaemonDeviceObservationSource::new(discovery.read(), changes, sink)
            .with_timing(DaemonDeviceObservationTiming { settle, safety_reread }, clock.clone())
    }

    fn states(snapshot: &DeviceDiscoverySnapshot) -> Vec<DeviceObservedState> {
        snapshot.devices.iter().map(|device| device.observed_state).collect()
    }

    #[test]
    fn only_a_session_changing_phase_can_ask_for_a_discovery() {
        use RuntimeLifecycleTransition as Transition;
        use trail_stream::RuntimeSessionLifecyclePhase as State;
        let session = |from, to| Transition::Session { from, to };
        assert!(may_change_catalog(&session(State::Creating, State::Ready)));
        assert!(may_change_catalog(&session(State::Ready, State::Retiring)));
        assert!(may_change_catalog(&Transition::QuarantineRecoveryStarted));
        assert!(may_change_catalog(&Transition::QuarantineRecoveryFinished));
        // Every operation takes and releases a lease: these would run a discovery per operation.
        assert!(!may_change_catalog(&Transition::LeaseAcquired));
        assert!(!may_change_catalog(&Transition::LeaseReleased));
        assert!(!may_change_catalog(&Transition::LeaseReleaseStale));
        assert!(!may_change_catalog(&Transition::ClaimAcquired));
        assert!(!may_change_catalog(&Transition::ClaimReleased));
    }

    #[test]
    fn a_physical_devices_route_change_alone_is_observable() {
        let snapshot = |transports: &[DeviceTransport], active: DeviceTransport| {
            let device_id = DeviceId::new(DeviceNamespace::AndroidDevice, "TESTSERIAL01").unwrap();
            let mut init =
                DeviceDescriptorInit::new(device_id, "moto g54 5G", "Android 15", DeviceObservedState::Started, 1);
            let connection =
                PhysicalDeviceConnection::new(transports.iter().copied(), active, "moto g54 5G", None, None);
            init.physical_connection = Some(connection.unwrap());
            snapshot_of(DeviceDescriptor::new(init).unwrap())
        };
        let usb = observable(&snapshot(&[DeviceTransport::Usb], DeviceTransport::Usb));
        let both = observable(&snapshot(&[DeviceTransport::Usb, DeviceTransport::Network], DeviceTransport::Usb));
        let wifi = observable(&snapshot(&[DeviceTransport::Network], DeviceTransport::Network));
        assert_ne!(usb, both);
        assert_ne!(both, wifi);
    }

    #[test]
    fn presence_memory_and_last_seen_are_part_of_what_the_observation_compares() {
        let phone_id = DeviceId::new(DeviceNamespace::IosDevice, "iphone-1").unwrap();
        let mut init =
            DeviceDescriptorInit::new(phone_id.clone(), "Test iPhone", "iOS 27.1", DeviceObservedState::Started, 1);
        init.boot_identity = Some("boot-iphone-1".to_owned());
        let connection =
            PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone18,1", None, None);
        init.physical_connection = Some(connection.unwrap());
        let present = |devices| DeviceDiscoverySnapshot {
            devices,
            diagnostics: Vec::new(),
            not_configured: Vec::new(),
            configuration_required: false,
        };
        let phone = DeviceDescriptor::new(init).unwrap();

        let connected =
            KnownDeviceMerge::merge(KnownDeviceMergeInput::new(present(vec![phone]), Vec::new(), 10));
        let mut input = KnownDeviceMergeInput::new(present(Vec::new()), connected.known.clone(), 20);
        input.previously_present = std::iter::once(phone_id).collect();
        let gone = KnownDeviceMerge::merge(input);
        let mut seen_later = connected.known[0].clone();
        seen_later.last_seen_milliseconds = 99;
        let later = KnownDeviceMerge::merge(KnownDeviceMergeInput::new(present(Vec::new()), vec![seen_later], 100));

        assert_ne!(observable(&connected.snapshot), observable(&gone.snapshot));
        assert_ne!(observable(&gone.snapshot), observable(&later.snapshot));
    }

    #[test]
    fn a_model_name_resolved_on_a_later_discovery_is_observable() {
        let device_id = DeviceId::new(DeviceNamespace::IosSimulator, "SIM").unwrap();
        let init = DeviceDescriptorInit::new(device_id, "My test phone", "iOS 27.2", DeviceObservedState::Started, 1);
        let unnamed = DeviceDescriptor::new(init).unwrap();
        let named = unnamed.with_model_name(Some("iPhone 17 Pro".to_owned())).unwrap();
        assert_ne!(observable(&snapshot_of(unnamed)), observable(&snapshot_of(named)));
    }

    #[tokio::test]
    async fn a_host_signal_is_pushed_after_one_discovery_and_a_burst_costs_one() {
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let discovery = ScriptedDiscovery::new(DeviceObservedState::Stopped);
        let signal = ChangeSignal::<()>::new();
        let watched = signal.clone();
        let changes = DaemonDeviceCatalogChanges::new(move || watched.changes(None));
        let settle = Duration::from_millis(50);
        let mut subscription = source(&discovery, changes, settle, Duration::from_secs(3_600), &clock).open().await;
        assert_eq!(states(&subscription.initial), [DeviceObservedState::Stopped]);
        assert_eq!(discovery.reads(), 1);

        // A boot writes several files in a row: a second signal lands while the settle window is open.
        discovery.observed.send_replace(DeviceObservedState::Started);
        signal.notify_all();
        clock.wait_for_sleep_until(50 * MILLISECOND).await;
        signal.notify_all();
        clock.advance_to(50 * MILLISECOND);

        let pushed = subscription.updates.next().await.unwrap();
        assert_eq!(states(&pushed), [DeviceObservedState::Started]);
        // No second settle sleep was armed: advancing past another window triggers no extra discovery.
        clock.advance_by(100 * MILLISECOND);
        assert_eq!(discovery.reads(), 2);
        subscription.close().await;
    }

    #[tokio::test]
    async fn without_signals_only_the_safety_interval_discovers_and_an_unchanged_catalog_is_not_pushed() {
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let discovery = ScriptedDiscovery::new(DeviceObservedState::Stopped);
        let changes = DaemonDeviceCatalogChanges::no_host_signals();
        let interval = Duration::from_millis(20);
        let mut subscription = source(&discovery, changes, Duration::ZERO, interval, &clock).open().await;
        // Fresh observation clocks on every read, same devices: nothing to push.
        clock.advance_to_sleep_until(20 * MILLISECOND).await;
        discovery.wait_for_reads(2).await;
        clock.advance_to_sleep_until(40 * MILLISECOND).await;
        discovery.wait_for_reads(3).await;

        discovery.observed.send_replace(DeviceObservedState::Started);
        clock.advance_to_sleep_until(60 * MILLISECOND).await;

        let pushed = subscription.updates.next().await.unwrap();
        assert_eq!(states(&pushed), [DeviceObservedState::Started]);
        subscription.close().await;
    }

    #[tokio::test]
    async fn with_neither_signals_nor_the_safety_interval_due_discovery_never_runs_again() {
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let discovery = ScriptedDiscovery::new(DeviceObservedState::Stopped);
        let changes = DaemonDeviceCatalogChanges::no_host_signals();
        let subscription =
            source(&discovery, changes, Duration::from_millis(1), Duration::from_secs(3_600), &clock).open().await;
        clock.wait_for_sleep_until(3_600_000 * MILLISECOND).await;
        clock.advance_by(1_000 * MILLISECOND);
        assert_eq!(discovery.reads(), 1);
        subscription.close().await;
    }
}
