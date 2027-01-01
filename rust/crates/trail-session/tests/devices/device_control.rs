//! Exclusive control of a device by a single agent: the state machine and the Runtime around it.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};

use tokio::sync::oneshot;
use trail_base::{
    DeviceId, DeviceNamespace, RuntimeIdGenerator, SharedClock, TrailErrorCode, TrailErrorDetail, TrailResult,
};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{SessionClientKind, SessionOperationKind, SessionOwnerRequest};
use trail_session::testing::{FakeRuntimeClock, FakeSessionAdapter, FakeSessionStage};
use trail_session::{DeviceControlHolder, DeviceControlState, RuntimeCoordinator, RuntimeCoordinatorConfiguration};

use crate::devices::support::runtime_with;

const SECOND: u64 = 1_000_000_000;
const GRACE: u64 = DeviceControlState::DEFAULT_GRACE_NANOSECONDS;

fn named_owner(
    instance: &str,
    kind: SessionClientKind,
    correlation: &str,
    operation: &str,
    name: Option<&str>,
) -> SessionOwnerRequest {
    SessionOwnerRequest::new(kind, instance, operation, correlation, name).unwrap()
}

fn control_owner(instance: &str, kind: SessionClientKind, name: Option<&str>) -> SessionOwnerRequest {
    named_owner(instance, kind, &format!("corr-{instance}"), "input.tap", name)
}

fn agent(instance: &str) -> SessionOwnerRequest {
    control_owner(instance, SessionClientKind::Mcp, None)
}

fn claude() -> SessionOwnerRequest {
    control_owner("mcp-claude", SessionClientKind::Mcp, Some("Claude Code"))
}

fn codex() -> SessionOwnerRequest {
    control_owner("cli-codex", SessionClientKind::Cli, Some("Codex"))
}

fn device() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, "CTRL-1").unwrap()
}

fn other_device() -> DeviceId {
    DeviceId::new(DeviceNamespace::AndroidEmulator, "CTRL-2").unwrap()
}

fn holder_instance(state: &DeviceControlState, device: &DeviceId, now: u64) -> Option<String> {
    state.holder(device, now).map(|holder| holder.client_instance_id)
}

// The state machine.

#[test]
fn one_agent_acquires_control_refreshes_across_calls_and_blocks_competing_agents_with_holder_details() {
    let mut state = DeviceControlState::default();
    let device = device();
    let (claude, codex) = (claude(), codex());

    let first = state.begin_opening(&device, &claude, "tok-1", SECOND).unwrap();
    assert!(first.changed);
    assert!(first.created_new_reservation);
    assert_eq!(
        state.holder(&device, SECOND),
        Some(DeviceControlHolder {
            client_kind: SessionClientKind::Mcp,
            client_instance_id: "mcp-claude".to_owned(),
            client_name: Some("Claude Code".to_owned()),
            active: true,
            since_monotonic_nanoseconds: SECOND,
        })
    );
    state.bind_lease(&device, "tok-1", "lease-1");

    // Competing agent is refused with structured holder details.
    let conflict = state.begin_opening(&device, &codex, "tok-codex", 2 * SECOND).unwrap_err();
    assert_eq!(conflict.code, TrailErrorCode::DeviceControlConflict);
    assert!(conflict.retryable);
    let details: Vec<_> = conflict.details.iter().filter(|detail| detail.key != "remediation").cloned().collect();
    assert_eq!(
        details,
        [
            TrailErrorDetail::new("deviceId", device.as_str()),
            TrailErrorDetail::new("holderInstanceId", "mcp-claude"),
            TrailErrorDetail::new("holderKind", "mcp"),
            TrailErrorDetail::new("holderActive", "true"),
            TrailErrorDetail::new("holderName", "Claude Code"),
        ]
    );

    // Same agent can open a second concurrent lease cleanly.
    let second_open = state.begin_opening(&device, &claude, "tok-2", 3 * SECOND).unwrap();
    assert!(!second_open.changed);
    assert!(!second_open.created_new_reservation);
    state.bind_lease(&device, "tok-2", "lease-2");

    // Another device stays completely independent.
    let on_other = state.begin_opening(&other_device(), &codex, "tok-other", 4 * SECOND).unwrap();
    assert!(on_other.created_new_reservation);
    assert_eq!(holder_instance(&state, &other_device(), 4 * SECOND).as_deref(), Some("cli-codex"));
}

#[test]
fn desktop_remote_daemon_and_test_clients_never_acquire_control_or_conflict_with_agents() {
    let mut state = DeviceControlState::default();
    let device = device();
    let claude = claude();
    let desktop = control_owner("desktop-1", SessionClientKind::Desktop, Some("Trail Desktop"));
    let remote = control_owner("remote-1", SessionClientKind::Remote, Some("iPhone"));
    let daemon = control_owner("traild-obs", SessionClientKind::Daemon, None);
    let test = control_owner("test-1", SessionClientKind::Test, None);

    for non_agent in [&desktop, &remote, &daemon, &test] {
        let result = state.begin_opening(&device, non_agent, "tok-h", SECOND).unwrap();
        assert!(!result.created_new_reservation);
        assert!(!result.changed);
        assert_eq!(state.holder(&device, SECOND), None);
    }

    // Even while an agent holds control, Desktop and Remote open sessions without conflict.
    let acquired = state.begin_opening(&device, &claude, "tok-c", 2 * SECOND).unwrap();
    assert!(acquired.created_new_reservation);
    for human in [&desktop, &remote] {
        let human_open = state.begin_opening(&device, human, "tok-h2", 3 * SECOND).unwrap();
        assert!(!human_open.created_new_reservation);
        assert!(!human_open.changed);
    }
    assert_eq!(holder_instance(&state, &device, 3 * SECOND).as_deref(), Some("mcp-claude"));
}

#[test]
fn inactivity_grace_holds_for_15_seconds_after_the_last_lease_closes_then_expires_cleanly() {
    let mut state = DeviceControlState::default();
    let device = device();
    let (claude, codex) = (claude(), codex());

    state.begin_opening(&device, &claude, "tok-1", SECOND).unwrap();
    state.bind_lease(&device, "tok-1", "lease-1");

    // Closing the last lease transitions holder to idle and arms the 15s grace deadline.
    assert!(state.lease_released(&device, "lease-1", 2 * SECOND));
    assert_eq!(state.holder(&device, 2 * SECOND).map(|holder| holder.active), Some(false));
    assert_eq!(state.next_deadline(), Some(2 * SECOND + GRACE));

    // Competing agent is still blocked during grace.
    let grace_error = state.begin_opening(&device, &codex, "tok-x", 10 * SECOND).unwrap_err();
    assert_eq!(grace_error.code, TrailErrorCode::DeviceControlConflict);
    assert!(grace_error.details.contains(&TrailErrorDetail::new("holderActive", "false")));

    // Re-entry by the same agent keeps the original since and clears the deadline.
    let refreshed = state.begin_opening(&device, &claude, "tok-2", 12 * SECOND).unwrap();
    assert!(refreshed.changed);
    let holder = state.holder(&device, 12 * SECOND).unwrap();
    assert!(holder.active);
    assert_eq!(holder.since_monotonic_nanoseconds, SECOND);
    assert_eq!(state.next_deadline(), None);
    state.bind_lease(&device, "tok-2", "lease-2");

    // Release again and expire after 15s.
    assert!(state.lease_released(&device, "lease-2", 20 * SECOND));
    assert!(state.expire(20 * SECOND + GRACE - 1).is_empty());
    assert_eq!(state.expire(20 * SECOND + GRACE), HashSet::from([device.clone()]));
    assert_eq!(state.holder(&device, 35 * SECOND), None);

    // Competing agent now acquires control immediately.
    let codex_open = state.begin_opening(&device, &codex, "tok-codex", 40 * SECOND).unwrap();
    assert!(codex_open.created_new_reservation);
    assert_eq!(holder_instance(&state, &device, 40 * SECOND).as_deref(), Some("cli-codex"));
}

#[test]
fn a_lease_released_before_its_bind_starts_the_owners_grace_and_leaves_no_lease_nobody_releases() {
    let mut state = DeviceControlState::default();
    let device = device();

    state.begin_opening(&device, &claude(), "tok-1", SECOND).unwrap();
    // The retire released the lease between the slot's grant and the bind.
    assert!(!state.lease_released(&device, "lease-1", 2 * SECOND));
    state.bind_lease(&device, "tok-1", "lease-1");

    // The grace runs from when the lease ended, not from when its bind arrived.
    assert_eq!(state.holder(&device, 3 * SECOND).map(|holder| holder.active), Some(false));
    assert_eq!(state.next_deadline(), Some(2 * SECOND + GRACE));

    // Nothing keeps the device locked: after the grace another agent acquires it.
    let after_grace = 2 * SECOND + GRACE;
    assert_eq!(state.expire(after_grace), HashSet::from([device.clone()]));
    let codex_open = state.begin_opening(&device, &codex(), "tok-codex", after_grace).unwrap();
    assert!(codex_open.created_new_reservation);
}

#[test]
fn a_release_with_no_open_pending_is_stale_and_records_nothing() {
    let mut state = DeviceControlState::default();
    let device = device();
    let claude = claude();

    state.begin_opening(&device, &claude, "tok-1", SECOND).unwrap();
    state.bind_lease(&device, "tok-1", "lease-1");
    // A repeated release of the same lease (the sink and the handle both report it).
    state.lease_released(&device, "lease-1", 2 * SECOND);
    assert!(!state.lease_released(&device, "lease-1", 2 * SECOND));

    // A new open and its lease are not affected by the old release ids.
    state.begin_opening(&device, &claude, "tok-2", 3 * SECOND).unwrap();
    state.bind_lease(&device, "tok-2", "lease-2");
    assert_eq!(state.holder(&device, 4 * SECOND).map(|holder| holder.active), Some(true));
    assert_eq!(state.next_deadline(), None);
}

#[test]
fn take_over_clears_active_pending_and_grace_reservations_without_rearming_grace_or_locking_out_agents() {
    let mut state = DeviceControlState::default();
    let device = device();

    state.begin_opening(&device, &claude(), "tok-1", SECOND).unwrap();
    state.bind_lease(&device, "tok-1", "lease-1");

    // Human clicks Take Over while Claude's lease is still in flight.
    let release = state.release_control(&device, 2 * SECOND);
    assert!(release.changed);
    assert_eq!(release.previous.map(|holder| holder.client_instance_id).as_deref(), Some("mcp-claude"));
    assert_eq!(state.holder(&device, 2 * SECOND), None);
    assert_eq!(state.next_deadline(), None);

    // Releasing again is an idempotent no-op.
    let repeat = state.release_control(&device, 2 * SECOND);
    assert!(!repeat.changed);
    assert_eq!(repeat.previous, None);

    // When Claude's in-flight lease finishes later, it must NOT re-arm grace or resurrect control.
    assert!(!state.lease_released(&device, "lease-1", 3 * SECOND));
    assert_eq!(state.holder(&device, 3 * SECOND), None);
    assert_eq!(state.next_deadline(), None);

    // No human lock: Codex can acquire cleanly on its next action.
    let reacquired = state.begin_opening(&device, &codex(), "tok-2", 4 * SECOND).unwrap();
    assert!(reacquired.created_new_reservation);
    assert_eq!(holder_instance(&state, &device, 4 * SECOND).as_deref(), Some("cli-codex"));
}

#[test]
fn a_failed_session_open_cancels_its_pending_reservation_and_leaves_no_ghost_lock() {
    let mut state = DeviceControlState::default();
    let device = device();

    state.begin_opening(&device, &claude(), "tok-fail", SECOND).unwrap();
    assert_eq!(holder_instance(&state, &device, SECOND).as_deref(), Some("mcp-claude"));
    assert!(state.cancel_opening(&device, "tok-fail"));
    assert_eq!(state.holder(&device, 2 * SECOND), None);
    assert_eq!(state.next_deadline(), None);

    // Competing agent acquires cleanly right after the failed open.
    let codex_open = state.begin_opening(&device, &codex(), "tok-ok", 3 * SECOND).unwrap();
    assert!(codex_open.created_new_reservation);
}

#[test]
fn stopping_the_device_clears_any_held_or_grace_reservation() {
    let mut state = DeviceControlState::default();
    let device = device();
    state.begin_opening(&device, &claude(), "tok-1", SECOND).unwrap();
    state.bind_lease(&device, "tok-1", "lease-1");
    assert!(state.device_stopped(&device));
    assert_eq!(state.holder(&device, 2 * SECOND), None);
    assert!(!state.device_stopped(&device));
}

// The Runtime around the state machine.

struct Fixture {
    runtime: Arc<RuntimeCoordinator>,
    device_id: DeviceId,
    clock: Arc<FakeRuntimeClock>,
    adapter: Arc<FakeSessionAdapter>,
}

fn control_device(native: &str) -> DeviceDescriptor {
    let id = DeviceId::new(DeviceNamespace::IosSimulator, native).unwrap();
    let mut init = DeviceDescriptorInit::new(id, "iPhone Control", "iOS 27", DeviceObservedState::Started, 1);
    init.boot_identity = Some("boot-ctrl".to_owned());
    DeviceDescriptor::new(init).unwrap()
}

fn fixture() -> Fixture {
    let device = control_device("SIM-CTRL-1");
    let device_id = device.device_id.clone();
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    let harness = runtime_with(vec![adapter.clone()], SECOND).unwrap();
    Fixture { runtime: harness.runtime, device_id, clock: harness.clock, adapter }
}

#[tokio::test]
async fn instance_discard_requires_the_holder_or_an_explicit_take_over_even_during_grace() {
    let id = DeviceId::new(DeviceNamespace::IosInstance, "a".repeat(32)).unwrap();
    let sibling = DeviceId::new(DeviceNamespace::IosInstance, "b".repeat(32)).unwrap();
    let mut init = DeviceDescriptorInit::new(id.clone(), "Example App", "iOS", DeviceObservedState::Started, 1);
    init.boot_identity = Some("instance-1".to_owned());
    let device = DeviceDescriptor::new(init).unwrap();
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-ios-instance",
        DeviceNamespace::IosInstance,
        vec![device],
        None,
        None,
        None,
    ));
    let runtime = runtime_with(vec![adapter], SECOND).unwrap().runtime;
    let holder = named_owner("mcp-1", SessionClientKind::Mcp, "c1", "input.tap", None);
    let other = named_owner("mcp-2", SessionClientKind::Mcp, "c2", "discard_instance", None);
    let same_id_other_kind = named_owner("mcp-1", SessionClientKind::Cli, "c3", "discard_instance", None);
    let session = runtime.open_session(&id, &holder).await.unwrap();

    let protected = || {
        for caller in [None, Some(&other), Some(&same_id_other_kind)] {
            let conflict =
                runtime.with_instance_discard_access(&id, caller, || panic!("withdrew a protected instance"));
            assert_eq!(conflict.unwrap_err().code, TrailErrorCode::DeviceControlConflict);
        }
        assert_eq!(runtime.with_instance_discard_access(&id, Some(&holder), || 1).unwrap(), 1);
        assert_eq!(runtime.with_instance_discard_access(&sibling, None, || 2).unwrap(), 2);
    };
    protected();
    session.close();
    assert!(!runtime.device_control_holder(&id).unwrap().active);
    protected();
    runtime.release_device_control(&id).unwrap();
    runtime.with_instance_discard_access(&id, None, || ()).unwrap();
    runtime.shutdown().await;
}

#[tokio::test]
async fn a_restart_inside_the_session_keeps_the_agents_control_so_no_other_agent_can_open_the_device() {
    let Fixture { runtime, device_id, adapter, .. } = fixture();
    adapter.set_restarts_in_session(true);

    let claude = named_owner("mcp-claude", SessionClientKind::Mcp, "c1", "input.tap", Some("Claude Code"));
    let codex = named_owner("cli-codex", SessionClientKind::Cli, "c2", "input.tap", Some("Codex"));

    let handle = runtime.open_session(&device_id, &claude).await.unwrap();
    runtime.restart_device(&device_id).await.unwrap();
    assert_eq!(adapter.in_session_restarts().len(), 1);

    // The Session and its lease rode through the reboot: the agent still holds the device.
    let holder = runtime.device_control_holder(&device_id).unwrap();
    assert_eq!(holder.client_instance_id, "mcp-claude");
    assert!(holder.active);

    let conflict = runtime.open_session(&device_id, &codex).await.unwrap_err();
    assert_eq!(conflict.code, TrailErrorCode::DeviceControlConflict);
    handle.close();
    runtime.shutdown().await;
}

#[tokio::test]
async fn coordinator_enforces_single_agent_control_allows_desktop_and_remote_and_clears_on_take_over() {
    let Fixture { runtime, device_id, clock, .. } = fixture();
    let claude = named_owner("mcp-claude", SessionClientKind::Mcp, "c1", "input.tap", Some("Claude Code"));
    let codex = named_owner("cli-codex", SessionClientKind::Cli, "c2", "input.tap", Some("Codex"));
    let desktop = named_owner("desktop-1", SessionClientKind::Desktop, "c3", "screen.stream", Some("Trail Desktop"));
    let remote = named_owner("remote-1", SessionClientKind::Remote, "c4", "screen.stream", Some("iPhone"));
    let holder = || runtime.device_control_holder(&device_id);

    // Claude runs one finite operation; grace keeps control for 15s.
    runtime.with_session(&device_id, &claude, SessionOperationKind::Change, |_| async { Ok(true) }).await.unwrap();
    let after_call = holder().unwrap();
    assert_eq!(after_call.client_instance_id, "mcp-claude");
    assert!(!after_call.active);

    // Desktop and Remote open concurrent sessions while Claude controls the device.
    let desktop_handle = runtime.open_session(&device_id, &desktop).await.unwrap();
    let remote_handle = runtime.open_session(&device_id, &remote).await.unwrap();

    // Competing agent Codex is blocked with device_control_conflict.
    let conflict = runtime.open_session(&device_id, &codex).await.unwrap_err();
    assert_eq!(conflict.code, TrailErrorCode::DeviceControlConflict);
    assert!(conflict.details.contains(&TrailErrorDetail::new("holderName", "Claude Code")));

    // Human Take Over clears control immediately without retiring the Session.
    let previous = runtime.release_device_control(&device_id);
    assert_eq!(previous.map(|holder| holder.client_instance_id).as_deref(), Some("mcp-claude"));
    assert_eq!(holder(), None);

    // Codex acquires control cleanly right after Take Over.
    runtime.with_session(&device_id, &codex, SessionOperationKind::Change, |_| async { Ok(true) }).await.unwrap();
    assert_eq!(holder().map(|holder| holder.client_instance_id).as_deref(), Some("cli-codex"));

    // Advancing the clock past 15s expires Codex's idle grace automatically.
    clock.advance_by(GRACE + SECOND);
    assert_eq!(holder(), None);
    desktop_handle.close();
    remote_handle.close();
    runtime.shutdown().await;
}

// Grace comes only from granted leases.

/// One step of an agent's open, applied to `DeviceControlState` at its own time.
#[derive(Debug, Clone, Copy)]
enum ControlStep {
    Cancel(&'static str),
    Bind(&'static str, &'static str),
    Release(&'static str),
    Abandon(&'static str),
}

use ControlStep::{Abandon, Bind, Cancel, Release};

/// Every order of `sequences` that keeps each sequence's own order.
fn interleavings<T: Copy>(sequences: &[&[T]]) -> Vec<Vec<T>> {
    let remaining: Vec<&[T]> = sequences.iter().copied().filter(|sequence| !sequence.is_empty()).collect();
    if remaining.is_empty() {
        return vec![Vec::new()];
    }
    let mut result = Vec::new();
    for index in 0..remaining.len() {
        let mut rest = remaining.clone();
        let head = rest[index][0];
        rest[index] = &rest[index][1..];
        for tail in interleavings(&rest) {
            let mut order = vec![head];
            order.extend(tail);
            result.push(order);
        }
    }
    result
}

fn grace_device() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosSimulator, "CTRL-GRACE").unwrap()
}

/// Runs `steps` one second apart from 2 s, after two opens of the same agent at 1 s (`creator`
/// made the reservation, `duplicate` joined it). Returns the time of each step.
fn run(steps: &[ControlStep], state: &mut DeviceControlState) -> Vec<u64> {
    let device = grace_device();
    let owner = agent("mcp-agent");
    let created = state.begin_opening(&device, &owner, "creator", SECOND).unwrap();
    assert!(created.created_new_reservation);
    let joined = state.begin_opening(&device, &owner, "duplicate", SECOND).unwrap();
    assert!(!joined.created_new_reservation);
    let mut times = Vec::new();
    for (now, step) in (2..).map(|offset| offset * SECOND).zip(steps) {
        times.push(now);
        match *step {
            Cancel(token) => {
                state.cancel_opening(&device, token);
            }
            Bind(token, lease) => {
                state.bind_lease(&device, token, lease);
            }
            Release(lease) => {
                state.lease_released(&device, lease, now);
            }
            Abandon(lease) => {
                state.abandon_lease(&device, lease);
            }
        }
    }
    times
}

#[test]
fn two_failed_opens_of_one_agent_leave_the_device_free_whichever_fails_first() {
    let orders = interleavings(&[&[Cancel("creator")], &[Cancel("duplicate")]]);
    assert_eq!(orders.len(), 2);
    let device = grace_device();
    for order in orders {
        let mut state = DeviceControlState::default();
        let end = *run(&order, &mut state).last().unwrap();
        assert_eq!(state.holder(&device, end), None, "{order:?}");
        assert_eq!(state.next_deadline(), None, "{order:?}");
        // Another agent is admitted at once, without waiting out a grace nobody used.
        let other = state.begin_opening(&device, &agent("cli-other"), "other", end).unwrap();
        assert!(other.created_new_reservation, "{order:?}");
    }
}

#[test]
fn a_lease_used_and_closed_keeps_its_grace_whatever_the_failed_open_does_in_every_order() {
    // The duplicate's lease is used and closed; the creator's open fails. The release may also
    // reach control before the bind (a retire released the lease between grant and bind).
    let used = interleavings(&[&[Cancel("creator")], &[Bind("duplicate", "lease-1"), Release("lease-1")]]);
    let released_before_bind =
        interleavings(&[&[Cancel("creator")], &[Release("lease-1"), Bind("duplicate", "lease-1")]]);
    let swapped_roles = interleavings(&[&[Cancel("duplicate")], &[Bind("creator", "lease-1"), Release("lease-1")]]);
    let orders = [used, released_before_bind, swapped_roles].concat();
    assert_eq!(orders.len(), 9);
    let device = grace_device();
    for order in orders {
        let mut state = DeviceControlState::default();
        let times = run(&order, &mut state);
        let release_index = order.iter().position(|step| matches!(step, Release(_))).unwrap();
        let released_at = times[release_index];
        let end = *times.last().unwrap();
        assert_eq!(state.holder(&device, end).map(|holder| holder.active), Some(false), "{order:?}");
        assert_eq!(state.next_deadline(), Some(released_at + GRACE), "{order:?}");
        assert!(state.holder(&device, released_at + GRACE - 1).is_some(), "{order:?}");
        assert!(state.holder(&device, released_at + GRACE).is_none(), "{order:?}");
        assert!(state.begin_opening(&device, &agent("cli-other"), "other", end).is_err(), "{order:?}");
    }
}

#[test]
fn a_lease_bound_but_never_handed_over_is_a_failed_open_no_grace_in_either_order() {
    let orders =
        interleavings(&[&[Cancel("creator")], &[Bind("duplicate", "lease-1"), Abandon("lease-1"), Release("lease-1")]]);
    let device = grace_device();
    for order in orders {
        let mut state = DeviceControlState::default();
        let end = *run(&order, &mut state).last().unwrap();
        assert_eq!(state.holder(&device, end), None, "{order:?}");
        assert_eq!(state.next_deadline(), None, "{order:?}");
    }
}

#[test]
fn a_failed_open_during_the_grace_neither_renews_nor_shortens_it() {
    let mut state = DeviceControlState::default();
    let device = grace_device();
    let owner = agent("mcp-agent");
    state.begin_opening(&device, &owner, "used", SECOND).unwrap();
    state.bind_lease(&device, "used", "lease-1");
    state.lease_released(&device, "lease-1", 2 * SECOND);
    assert_eq!(state.next_deadline(), Some(2 * SECOND + GRACE));

    // The same agent tries again during the grace; both opens fail, in either order.
    for (first, last) in [("retry-a", "retry-b"), ("retry-d", "retry-c")] {
        state.begin_opening(&device, &owner, first, 3 * SECOND).unwrap();
        state.begin_opening(&device, &owner, last, 4 * SECOND).unwrap();
        assert_eq!(state.holder(&device, 5 * SECOND).map(|holder| holder.active), Some(true));
        assert_eq!(state.next_deadline(), None);
        state.cancel_opening(&device, first);
        state.cancel_opening(&device, last);
        assert_eq!(state.next_deadline(), Some(2 * SECOND + GRACE));
        assert_eq!(state.holder(&device, 5 * SECOND).map(|holder| holder.active), Some(false));
    }
    let since = state.holder(&device, 2 * SECOND + GRACE - 1).map(|holder| holder.since_monotonic_nanoseconds);
    assert_eq!(since, Some(SECOND));
    assert_eq!(state.holder(&device, 2 * SECOND + GRACE), None);
}

#[test]
fn an_open_pending_past_the_grace_keeps_control_while_it_waits_and_its_failure_frees_the_device() {
    let mut state = DeviceControlState::default();
    let device = grace_device();
    let owner = agent("mcp-agent");
    state.begin_opening(&device, &owner, "used", SECOND).unwrap();
    state.bind_lease(&device, "used", "lease-1");
    state.lease_released(&device, "lease-1", 2 * SECOND);

    state.begin_opening(&device, &owner, "slow", 3 * SECOND).unwrap();
    let past_grace = 2 * SECOND + GRACE + SECOND;
    assert!(state.expire(past_grace).is_empty());
    assert_eq!(state.holder(&device, past_grace).map(|holder| holder.active), Some(true));

    state.cancel_opening(&device, "slow");
    assert_eq!(state.holder(&device, past_grace), None);
    assert_eq!(state.expire(past_grace), HashSet::from([device.clone()]));
    let other = state.begin_opening(&device, &agent("cli-other"), "other", past_grace).unwrap();
    assert!(other.created_new_reservation);
}

#[test]
fn a_later_lease_release_renews_the_grace_an_earlier_one_bound_late_does_not_shorten_it() {
    let mut state = DeviceControlState::default();
    let device = grace_device();
    let owner = agent("mcp-agent");
    state.begin_opening(&device, &owner, "first", SECOND).unwrap();
    state.begin_opening(&device, &owner, "second", SECOND).unwrap();
    state.begin_opening(&device, &owner, "third", SECOND).unwrap();
    // lease-early ended at 2 s before its bind; lease-late ends at 5 s.
    state.lease_released(&device, "lease-early", 2 * SECOND);
    state.bind_lease(&device, "first", "lease-late");
    state.lease_released(&device, "lease-late", 5 * SECOND);
    state.bind_lease(&device, "second", "lease-early");
    state.cancel_opening(&device, "third");
    assert_eq!(state.next_deadline(), Some(5 * SECOND + GRACE));
}

#[test]
fn an_open_from_before_take_over_or_a_device_stop_never_moves_the_new_holder_or_its_grace() {
    let device = grace_device();
    for clearing in ["takeOver", "stopped"] {
        let mut state = DeviceControlState::default();
        let owner = agent("mcp-agent");
        let next = agent("mcp-next");
        state.begin_opening(&device, &owner, "old-bound", SECOND).unwrap();
        state.begin_opening(&device, &owner, "old-failed", SECOND).unwrap();
        if clearing == "takeOver" {
            state.release_control(&device, 2 * SECOND);
        } else {
            state.device_stopped(&device);
        }
        state.begin_opening(&device, &next, "new", 3 * SECOND).unwrap();
        state.bind_lease(&device, "new", "lease-new");
        state.lease_released(&device, "lease-new", 4 * SECOND);
        state.begin_opening(&device, &next, "new-pending", 5 * SECOND).unwrap();

        // The earlier generation's opens finish late: one bound and used, one failed.
        let late_bind = state.bind_lease(&device, "old-bound", "lease-old");
        let late_release = state.lease_released(&device, "lease-old", 6 * SECOND);
        let late_cancel = state.cancel_opening(&device, "old-failed");
        assert!(!late_bind && !late_release && !late_cancel, "{clearing}");
        assert_eq!(holder_instance(&state, &device, 6 * SECOND).as_deref(), Some("mcp-next"), "{clearing}");

        state.cancel_opening(&device, "new-pending");
        assert_eq!(state.next_deadline(), Some(4 * SECOND + GRACE), "{clearing}");
    }
}

// Grace across waiting opens.

/// Counts the ids the runtime makes per prefix, so a test can wait until an open has reserved
/// control and queued on its device (both make an id).
#[derive(Default)]
struct ObservedIdGenerator(Mutex<ObservedIds>);

#[derive(Default)]
struct ObservedIds {
    sequence: u64,
    counts: HashMap<String, usize>,
    observers: Vec<(String, usize, oneshot::Sender<()>)>,
}

impl RuntimeIdGenerator for ObservedIdGenerator {
    fn make_id(&self, prefix: &str) -> String {
        let mut state = self.0.lock().unwrap();
        state.sequence += 1;
        let count = state.counts.entry(prefix.to_owned()).or_default();
        *count += 1;
        let count = *count;
        let (ready, waiting): (Vec<_>, Vec<_>) = std::mem::take(&mut state.observers)
            .into_iter()
            .partition(|(wanted, at, _)| wanted == prefix && *at <= count);
        state.observers = waiting;
        for (_, _, observer) in ready {
            let _ = observer.send(());
        }
        format!("{prefix}-{}", state.sequence)
    }
}

impl ObservedIdGenerator {
    async fn wait_for(&self, count: usize, prefix: &str) {
        let observed = {
            let mut state = self.0.lock().unwrap();
            if state.counts.get(prefix).copied().unwrap_or(0) >= count {
                return;
            }
            let (sender, receiver) = oneshot::channel();
            state.observers.push((prefix.to_owned(), count, sender));
            receiver
        };
        observed.await.unwrap();
    }
}

async fn cancelled_waiting_opens(creator_fails_first: bool) {
    let device = control_device("SIM-CTRL-WAIT");
    let device_id = device.device_id.clone();
    let clock = Arc::new(FakeRuntimeClock::new(SECOND));
    let adapter = Arc::new(FakeSessionAdapter::new(vec![device]));
    let ids = Arc::new(ObservedIdGenerator::default());
    let mut configuration = RuntimeCoordinatorConfiguration::new("boot-daemon", vec![adapter.clone()]);
    configuration.clock = clock.clone() as SharedClock;
    configuration.id_generator = ids.clone();
    let runtime = RuntimeCoordinator::new(configuration).unwrap();
    let create = adapter.barrier(FakeSessionStage::Create);
    create.close();

    let waiting_agent =
        |correlation: &'static str| named_owner("mcp-agent", SessionClientKind::Mcp, correlation, "input.tap", None);
    let open = |correlation: &'static str| {
        let (runtime, device_id, owner) = (runtime.clone(), device_id.clone(), waiting_agent(correlation));
        tokio::spawn(async move { runtime.open_session(&device_id, &owner).await })
    };
    // The creator reserves control and starts the Session; the duplicate joins as a waiter.
    let creator = open("c1");
    create.wait_for_arrivals(1).await;
    ids.wait_for(1, "waiter").await;
    let duplicate = open("c2");
    ids.wait_for(2, "waiter").await;
    assert_eq!(runtime.device_control_holder(&device_id).map(|holder| holder.active), Some(true));

    let tasks = if creator_fails_first { [creator, duplicate] } else { [duplicate, creator] };
    for task in tasks {
        task.abort();
        assert!(task.await.is_err_and(|error| error.is_cancelled()));
    }

    // Neither open was granted a lease, so nothing holds the device: no grace at all.
    assert_eq!(runtime.device_control_holder(&device_id), None);
    clock.advance_by(GRACE - 1);
    assert_eq!(runtime.device_control_holder(&device_id), None);

    create.open();
    let other = named_owner("cli-other", SessionClientKind::Mcp, "c3", "input.tap", None);
    let used: TrailResult<bool> =
        runtime.with_session(&device_id, &other, SessionOperationKind::Change, |_| async { Ok(true) }).await;
    used.unwrap();
    assert_eq!(
        runtime.device_control_holder(&device_id).map(|holder| holder.client_instance_id).as_deref(),
        Some("cli-other")
    );
    runtime.shutdown().await;
}

#[tokio::test]
async fn two_opens_of_one_agent_that_wait_on_the_device_and_are_cancelled_leave_it_free() {
    for creator_fails_first in [true, false] {
        cancelled_waiting_opens(creator_fails_first).await;
    }
}
