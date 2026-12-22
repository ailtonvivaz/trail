//! Who is present on a device, from the leases on its Session.

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};

use tokio::sync::Notify;
use trail_base::{Buffering, DeviceId, DeviceNamespace, EventSender, EventStream, event_stream};
use trail_daemon_application::{
    DRIVER_GRACE_NANOSECONDS as GRACE, DeviceDriverDirectory, DeviceDriverPresence, DeviceDriverSource,
};
use trail_daemon_runtime::{DaemonRuntimeService, DaemonRuntimeServiceConfiguration};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{
    SessionClientKind, SessionHealth, SessionLifecycleState, SessionOwnerRequest, SessionOwnerSnapshot,
    SessionReadiness, SessionSnapshot,
};
use trail_session::testing::{FakeIdGenerator, FakeRuntimeClock, FakeSessionAdapter};
use trail_session::{DeviceControlChanges, DeviceControlHolder, SessionLeaseChange, SessionLeaseChangeKind};

const SECOND: u64 = 1_000_000_000;

fn device() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, "AAAA").unwrap()
}

fn other() -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel").unwrap()
}

fn owner(instance_id: &str, kind: SessionClientKind, name: Option<&str>, acquired: u64) -> SessionOwnerSnapshot {
    SessionOwnerSnapshot {
        owner_id: format!("owner-{instance_id}-{acquired}"),
        client_kind: kind,
        client_instance_id: instance_id.to_owned(),
        operation: "input.tap".to_owned(),
        correlation_id: "corr".to_owned(),
        acquired_monotonic_nanoseconds: acquired,
        client_name: name.map(str::to_owned),
        lease_id: None,
    }
}

fn session(device_id: DeviceId, owners: Vec<SessionOwnerSnapshot>) -> SessionSnapshot {
    SessionSnapshot {
        session_id: format!("session-{}", device_id.as_str()),
        device_id,
        daemon_boot_id: "boot".to_owned(),
        generation: 1,
        boot_identity: None,
        state: SessionLifecycleState::Ready,
        readiness: SessionReadiness::Ready,
        refcount: owners.len(),
        owners,
        claims: Vec::new(),
        health: SessionHealth::Healthy,
        created_monotonic_nanoseconds: 0,
        idle_since_monotonic_nanoseconds: None,
        last_failure: None,
        stale_release_count: 0,
        passive_companions: 0,
    }
}

fn instances(presence: &DeviceDriverPresence) -> Vec<String> {
    presence.drivers(&device()).iter().map(|driver| driver.author.instance_id.clone()).collect()
}

fn active(presence: &DeviceDriverPresence) -> Vec<bool> {
    presence.drivers(&device()).iter().map(|driver| driver.active).collect()
}

fn names(presence: &DeviceDriverPresence) -> Vec<Option<String>> {
    presence.drivers(&device()).iter().map(|driver| driver.author.name.clone()).collect()
}

fn changed_device() -> HashSet<DeviceId> {
    HashSet::from([device()])
}

#[test]
fn clients_with_a_lease_are_present_oldest_first() {
    let mut presence = DeviceDriverPresence::new();
    let mut desktop = owner("desktop-1", SessionClientKind::Desktop, Some("Trail · lane"), 2 * SECOND);
    desktop.operation = "screen.stream".to_owned();
    let cli = owner("cli-claude-s1", SessionClientKind::Cli, Some("Claude Code"), 5 * SECOND);
    let changed = presence.apply(&[session(device(), vec![cli, desktop])], 6 * SECOND);
    assert_eq!(changed, changed_device());
    assert_eq!(instances(&presence), ["desktop-1", "cli-claude-s1"]);
    assert_eq!(active(&presence), [true, true]);
    assert_eq!(names(&presence)[1].as_deref(), Some("Claude Code"));
    assert!(presence.drivers(&other()).is_empty());
}

#[test]
fn the_daemons_own_and_test_owners_never_count() {
    let mut presence = DeviceDriverPresence::new();
    let owners = vec![
        owner("traild-observations", SessionClientKind::Daemon, None, 0),
        owner("traild-crash-capture", SessionClientKind::Daemon, None, 0),
        owner("test-1", SessionClientKind::Test, None, 0),
        owner("legacy", SessionClientKind::Unknown, None, 0),
    ];
    assert!(presence.apply(&[session(device(), owners)], SECOND).is_empty());
    assert!(presence.drivers(&device()).is_empty());
    assert_eq!(presence.next_deadline(), None);
}

#[test]
fn several_leases_of_one_client_are_one_entry() {
    let mut presence = DeviceDriverPresence::new();
    let named = owner("mcp-1", SessionClientKind::Mcp, Some("Codex"), 3 * SECOND);
    let mut unnamed = owner("mcp-1", SessionClientKind::Mcp, None, SECOND);
    unnamed.operation = "screen.image".to_owned();
    presence.apply(&[session(device(), vec![named, unnamed])], 4 * SECOND);
    let drivers = presence.drivers(&device());
    assert_eq!(drivers.len(), 1);
    assert_eq!(drivers[0].since_monotonic_nanoseconds, SECOND);
    assert_eq!(drivers[0].author.name.as_deref(), Some("Codex"));
}

#[test]
fn a_client_stays_fifteen_seconds_after_its_last_lease() {
    let mut presence = DeviceDriverPresence::new();
    let cli = owner("cli-claude-s1", SessionClientKind::Cli, Some("Claude Code"), SECOND);
    presence.apply(&[session(device(), vec![cli])], SECOND);

    // The command ended: the Session has no owner left, or no Session at all.
    assert_eq!(presence.apply(&[], 2 * SECOND), changed_device());
    assert_eq!(active(&presence), [false]);
    assert_eq!(presence.next_deadline(), Some(2 * SECOND + GRACE));

    // Nothing changes before the deadline.
    assert!(presence.expire(2 * SECOND + GRACE - 1).is_empty());
    assert_eq!(presence.drivers(&device()).len(), 1);

    assert_eq!(presence.expire(2 * SECOND + GRACE), changed_device());
    assert!(presence.drivers(&device()).is_empty());
    assert_eq!(presence.next_deadline(), None);
}

#[test]
fn coming_back_within_the_grace_keeps_the_presence_and_its_start() {
    let mut presence = DeviceDriverPresence::new();
    let cli = |acquired| session(device(), vec![owner("cli-claude-s1", SessionClientKind::Cli, None, acquired)]);
    presence.apply(&[cli(SECOND)], SECOND);
    presence.apply(&[], 2 * SECOND);
    assert_eq!(presence.apply(&[cli(10 * SECOND)], 10 * SECOND), changed_device());
    assert_eq!(active(&presence), [true]);
    assert_eq!(presence.drivers(&device())[0].since_monotonic_nanoseconds, SECOND);
    assert_eq!(presence.next_deadline(), None);
}

#[test]
fn an_unchanged_snapshot_changes_nothing() {
    let mut presence = DeviceDriverPresence::new();
    let snapshots = [session(device(), vec![owner("cli-1", SessionClientKind::Cli, None, SECOND)])];
    presence.apply(&snapshots, SECOND);
    assert!(presence.apply(&snapshots, 3 * SECOND).is_empty());
}

#[test]
fn a_name_learned_later_replaces_none() {
    let mut presence = DeviceDriverPresence::new();
    let unnamed = owner("mcp-1", SessionClientKind::Mcp, None, SECOND);
    presence.apply(&[session(device(), vec![unnamed])], SECOND);
    let named = owner("mcp-1", SessionClientKind::Mcp, Some("Claude Code"), 4 * SECOND);
    assert_eq!(presence.apply(&[session(device(), vec![named])], 4 * SECOND), changed_device());
    assert_eq!(names(&presence), [Some("Claude Code".to_owned())]);
}

fn change(
    kind: SessionLeaseChangeKind,
    instance_id: &str,
    lease: &str,
    client_kind: SessionClientKind,
    name: Option<&str>,
    time: u64,
) -> SessionLeaseChange {
    let mut lease_owner = owner(instance_id, client_kind, name, time);
    lease_owner.lease_id = Some(lease.to_owned());
    SessionLeaseChange {
        kind,
        device_id: device(),
        lease_id: lease.to_owned(),
        owner: lease_owner,
        timestamp_monotonic_nanoseconds: time,
    }
}

#[test]
fn a_lease_taken_and_let_go_between_reads_still_shows_its_client() {
    use SessionLeaseChangeKind::{Acquired, Released};
    let mut presence = DeviceDriverPresence::new();
    presence.apply(&[], 0);
    let gemini = |kind, time| change(kind, "cli-gemini-pid-9", "l1", SessionClientKind::Cli, Some("Gemini CLI"), time);
    assert_eq!(presence.record(&gemini(Acquired, SECOND), SECOND), changed_device());
    assert_eq!(presence.record(&gemini(Released, SECOND + 5), SECOND + 5), changed_device());
    assert_eq!(names(&presence), [Some("Gemini CLI".to_owned())]);
    assert_eq!(active(&presence), [false]);
    assert_eq!(presence.next_deadline(), Some(SECOND + 5 + GRACE));
}

#[test]
fn a_client_is_active_until_its_last_lease_ends() {
    use SessionLeaseChangeKind::{Acquired, Released};
    let mut presence = DeviceDriverPresence::new();
    let mcp = |kind, lease, time| change(kind, "mcp-1", lease, SessionClientKind::Mcp, None, time);
    presence.record(&mcp(Acquired, "a", SECOND), SECOND);
    presence.record(&mcp(Acquired, "b", 2 * SECOND), 2 * SECOND);
    assert!(presence.record(&mcp(Released, "a", 3 * SECOND), 3 * SECOND).is_empty());
    assert_eq!(active(&presence), [true]);
    presence.record(&mcp(Released, "b", 4 * SECOND), 4 * SECOND);
    assert_eq!(active(&presence), [false]);
}

#[test]
fn a_seeded_lease_ends_by_its_change() {
    use SessionLeaseChangeKind::{Acquired, Released};
    let mut presence = DeviceDriverPresence::new();
    let mut seeded = owner("desktop-1", SessionClientKind::Desktop, None, SECOND);
    seeded.lease_id = Some("l7".to_owned());
    presence.apply(&[session(device(), vec![seeded])], SECOND);
    let desktop = |kind, time| change(kind, "desktop-1", "l7", SessionClientKind::Desktop, None, time);
    // Taken again while the Sessions were read: nothing changes.
    assert!(presence.record(&desktop(Acquired, SECOND), 2 * SECOND).is_empty());
    presence.record(&desktop(Released, 3 * SECOND), 3 * SECOND);
    assert_eq!(active(&presence), [false]);
}

#[test]
fn the_daemons_own_lease_changes_never_count() {
    let mut presence = DeviceDriverPresence::new();
    let daemon =
        change(SessionLeaseChangeKind::Acquired, "traild-observations", "d", SessionClientKind::Daemon, None, 1);
    assert!(presence.record(&daemon, 1).is_empty());
    assert!(presence.drivers(&device()).is_empty());
}

#[test]
fn the_wire_carries_client_active_and_since() {
    let mut presence = DeviceDriverPresence::new();
    let cli = owner("cli-1", SessionClientKind::Cli, Some("Ghostty"), 7);
    presence.apply(&[session(device(), vec![cli])], 8);
    let holder = DeviceControlHolder {
        client_kind: SessionClientKind::Cli,
        client_instance_id: "cli-1".to_owned(),
        client_name: Some("Ghostty".to_owned()),
        active: true,
        since_monotonic_nanoseconds: 7,
    };
    let wire = trail_wire::device_drivers(&presence.drivers(&device()), Some(&holder), &device());
    assert_eq!(wire.device_id, device().as_str());
    assert_eq!(
        serde_json::to_value(&wire.drivers).unwrap(),
        serde_json::json!([{
            "client": { "kind": "cli", "instanceId": "cli-1", "name": "Ghostty" },
            "active": true,
            "sinceMonotonicNanoseconds": 7,
        }])
    );
    let controller = wire.controller.expect("the holder is the controller");
    assert_eq!(controller.client.instance_id, "cli-1");
    assert_eq!(controller.client.name.as_deref(), Some("Ghostty"));
    assert!(controller.active);
}

#[test]
fn clearing_the_grace_drops_an_idle_driver_at_once_on_take_over() {
    let mut presence = DeviceDriverPresence::new();
    let agent = owner("mcp-claude", SessionClientKind::Mcp, Some("Claude Code"), SECOND);
    presence.apply(&[session(device(), vec![agent])], SECOND);
    presence.apply(&[], 2 * SECOND);
    assert_eq!(active(&presence), [false]);
    assert!(presence.clear_grace(&device(), "mcp-claude"));
    assert!(presence.drivers(&device()).is_empty());
    assert_eq!(presence.next_deadline(), None);
    assert!(!presence.clear_grace(&device(), "mcp-claude"));
}

/// Control as the runtime keeps it, with no leases. Reading who controls `busy` waits while the
/// gate is closed, so the directory stops reading control changes.
struct GatedControl {
    runtime: Arc<DaemonRuntimeService>,
    busy: DeviceId,
    closed: (Mutex<bool>, Condvar),
    arrived: Notify,
    waiting: AtomicBool,
    leases: Mutex<Vec<EventSender<SessionLeaseChange>>>,
}

impl GatedControl {
    fn set_closed(&self, closed: bool) {
        *self.closed.0.lock().unwrap() = closed;
        self.closed.1.notify_all();
    }
}

impl DeviceDriverSource for GatedControl {
    fn lease_changes(&self) -> EventStream<SessionLeaseChange> {
        let (sender, stream) = event_stream(Buffering::Unbounded);
        self.leases.lock().unwrap().push(sender);
        stream
    }

    fn sessions(&self) -> Vec<SessionSnapshot> {
        Vec::new()
    }

    fn control_holder(&self, device_id: &DeviceId) -> Option<DeviceControlHolder> {
        if *device_id == self.busy {
            let mut closed = self.closed.0.lock().unwrap();
            if *closed {
                self.waiting.store(true, Ordering::SeqCst);
                self.arrived.notify_one();
            }
            while *closed {
                closed = self.closed.1.wait(closed).unwrap();
            }
        }
        self.runtime.device_control_holder(device_id)
    }

    fn control_changes(&self) -> Option<DeviceControlChanges> {
        Some(self.runtime.device_control_changes())
    }
}

// The gate blocks a worker thread, so the runtime needs others.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_device_changed_once_while_the_directory_is_busy_still_reaches_its_feed_whatever_else_changes() {
    for changes_of_b in [15, 16, 17, 64] {
        let named = |native: &str| DeviceId::new(DeviceNamespace::IosSimulator, native).unwrap();
        let (a, b, busy, last) = (named("DIR-A"), named("DIR-B"), named("DIR-BUSY"), named("DIR-LAST"));
        let devices = [&a, &b, &busy, &last]
            .map(|id| {
                let mut init = DeviceDescriptorInit::new(
                    id.clone(),
                    id.as_str(),
                    "iOS Test",
                    DeviceObservedState::Started,
                    1,
                );
                init.boot_identity = Some(format!("boot-{id}"));
                DeviceDescriptor::new(init).unwrap()
            })
            .to_vec();
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let mut configuration = DaemonRuntimeServiceConfiguration::new(
            "daemon-directory",
            vec![Arc::new(FakeSessionAdapter::new(devices))],
        );
        configuration.clock = clock.clone();
        configuration.id_generator = Arc::new(FakeIdGenerator::new());
        let runtime = Arc::new(DaemonRuntimeService::new(configuration).unwrap());
        let source = Arc::new(GatedControl {
            runtime: runtime.clone(),
            busy: busy.clone(),
            closed: (Mutex::new(false), Condvar::new()),
            arrived: Notify::new(),
            waiting: AtomicBool::new(false),
            leases: Mutex::default(),
        });
        let directory = DeviceDriverDirectory::new(clock, source.clone());
        let agent = |instance: &str| {
            SessionOwnerRequest::new(SessionClientKind::Mcp, instance, "input.tap", "corr", None).unwrap()
        };
        let mut any_change = directory.all_changes();
        let mut feed_a = directory.changes(&a);
        let mut feed_busy = directory.changes(&busy);
        let mut feed_last = directory.changes(&last);
        assert_eq!(feed_a.next().await.unwrap().controller, None);
        assert_eq!(feed_busy.next().await.unwrap().controller, None);
        assert_eq!(feed_last.next().await.unwrap().controller, None);

        source.set_closed(true);
        let busy_session = runtime.open_session(&busy, &agent("mcp-busy")).await.unwrap();
        source.arrived.notified().await;
        assert!(source.waiting.load(Ordering::SeqCst));
        assert!(any_change.next().await.is_some());

        // While the directory waits: A changes once, B many times, then the last device.
        let a_session = runtime.open_session(&a, &agent("mcp-agent")).await.unwrap();
        for index in 0..changes_of_b {
            if index % 2 == 0 {
                runtime.open_session(&b, &agent("mcp-other")).await.unwrap().handle.close();
            } else {
                runtime.release_device_control(&b);
            }
        }
        let last_session = runtime.open_session(&last, &agent("mcp-last")).await.unwrap();
        source.set_closed(false);

        // The last device's snapshot arrives after every earlier change was handled.
        while feed_last.next().await.expect("the feed is open").controller.is_none() {}
        assert!(any_change.next().await.is_some());
        directory.stop();
        let mut latest_a = None;
        while let Some(snapshot) = feed_a.next().await {
            latest_a = Some(snapshot);
        }
        // No new event on A: its one change was not dropped behind B's.
        let controller = latest_a.and_then(|snapshot| snapshot.controller).expect("A is controlled");
        assert_eq!(controller.client_instance_id, "mcp-agent", "{changes_of_b}");
        assert!(controller.active);
        drop((busy_session, a_session, last_session));
    }
}
